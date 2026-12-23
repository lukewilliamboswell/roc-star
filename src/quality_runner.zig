//! The embedded quality supervisor. Roc values never cross its process boundary.
//!
//! Every example is materialized once, copied into host storage, and executed in
//! one new process. Baselines contain complete observations, never sampled costs.
const std = @import("std");
const native = @import("native.zig");
const builtin = @import("builtin");
const suite_wire = @import("suite_wire.zig");
const fuzz_regions = @import("fuzz_regions.zig");
const observation = @import("observation.zig");
/// Public so the native fixture can switch on agent output as a target does.
pub const agent = @import("perf/agent.zig");
const commands = @import("commands.zig");
const memory_limit = @import("memory_limit.zig");
const job_child = @import("job_child.zig");
const exit_cause = @import("exit_cause.zig");
pub const minimize = @import("minimize.zig");
pub const supervision = @import("supervision.zig");
pub const time_limit = @import("time_limit.zig");
const verdicts = @import("verdict.zig");
const suite_reasons = @import("suite_reasons.zig");
const Allocator = std.mem.Allocator;

pub const worker_format = "roc-star-worker/1";
pub const baseline_format = "roc-star-baseline/1";
pub const report_format = "roc-star-quality/2";
pub const preparation_format = "roc-star-examples/1";
pub const metric_version = "roc-star-allocations/1";
pub const max_input_len = 2 * 1024 * 1024;
/// The largest single input `replay`, `show`, `measure` and `validate` give a
/// worker: a recording of a run, which is far longer than an input a campaign
/// mutates. It is the budget every JSON file exchanged with a worker already
/// has, and a recording is JSON lines. `max_input_len` still sizes the shared
/// `Health.input` buffer, which keeps the first 2 MiB of a longer input, and
/// bounds corpus inputs, declared examples and `--max-input-size`.
pub const max_recording_len = max_json_len;
/// Keep equal to the host's goal inventory capacity.
pub const max_goals = 1024;
pub const max_goal_name_bytes = 128;
const max_json_len = 32 * 1024 * 1024;
const max_breadcrumb_len = 64 * 1024;
const model_histogram_bins = 64 + 18 * 8;

pub const Example = struct { name: []const u8, revision: []const u8, bytes: []const u8, shown_sha256: []const u8 = "" };
pub const Capture = enum { normal, detailed };
pub const RejectReason = enum(u8) {
    none = 0,
    decode_malformed = 1,
    property_reject = 2,
    decode_budget = 3,
    decode_version = 4,

    pub fn fromStatus(status: u8) RejectReason {
        return switch (status) {
            0 => .none,
            1 => .decode_malformed,
            2 => .property_reject,
            3 => .decode_budget,
            4 => .decode_version,
            else => .property_reject,
        };
    }

    pub fn isDecodeFailure(self: RejectReason) bool {
        return switch (self) {
            .decode_malformed, .decode_budget, .decode_version => true,
            .none, .property_reject => false,
        };
    }
};
pub const WorkerResult = struct {
    accepted: bool,
    reject_reason: RejectReason = .none,
    metric_valid: bool,
    trace_rules_passed: bool,
    capture_complete: bool,
    observations_json: []const u8,
    diagnostics_json: ?[]const u8 = null,
    /// The size of the inventory this worker saw, and the goals its input reached.
    goals_declared: u64 = 0,
    goals_reached: []const []const u8 = &.{},
};
pub const Adapter = struct {
    prepare_examples: *const fn (Allocator) anyerror![]const Example,
    /// The target's declared goals, in declaration order. Absent means none.
    prepare_goals: ?*const fn (Allocator) anyerror![]const []const u8 = null,
    run_one: *const fn (Allocator, []const u8, Capture) anyerror!WorkerResult,
    show: *const fn (Allocator, []const u8) anyerror![]const u8,
    original_snapshot: ?*const fn (Allocator, []align(64) const u8) anyerror![]const u8 = null,
    paired_target: ?*const fn (Allocator) anyerror![]const u8 = null,
    /// The selected targets that no check applies to, and whether the target
    /// itself is among them.
    unchecked: []const verdicts.Nothing = &.{},
    checks: bool = true,
};

const WorkerWire = struct {
    format: []const u8,
    metric_version: []const u8,
    accepted: bool,
    reject_reason: RejectReason = .none,
    metric_valid: bool,
    trace_rules_passed: bool,
    capture_complete: bool,
    observations: std.json.Value,
    diagnostics: ?std.json.Value = null,
    goals_declared: u64 = 0,
    goals_reached: []const []const u8 = &.{},
    trace: ?TraceFacts = null,
};

/// What a trace target says of how it accepted a recording: Roc telemetry
/// tag 30, one JSON object from platform/Model.roc.
pub const TraceFacts = struct {
    /// The start state came from the recording and not from the machine.
    from_snapshot: bool = false,
    /// Null when the target names no hidden steps. Otherwise the fewest steps
    /// that the recording does not hold and its explanation needs, and the
    /// most states the run may have been in at one time.
    hidden_steps: ?u64 = null,
    possible_states: ?u64 = null,
    /// What the recorded events alone would have got; empty when accepted.
    without_hidden: []const u8 = "",
    /// Why the search for hidden steps gave no verdict. The target then
    /// rejects the input, which decides nothing about the recording.
    undecided: ?[]const u8 = null,
};

/// Of the one input this worker checks.
var trace_facts: ?TraceFacts = null;

pub fn traceFacts(bytes: []const u8) void {
    // `bytes` is freed when the target returns.
    trace_facts = (std.json.parseFromSlice(TraceFacts, std.heap.c_allocator, bytes, .{ .allocate = .alloc_always }) catch |err| failError(err)).value;
}

const PreparationWire = struct { format: []const u8, examples: []const Example, goals: []const []const u8 = &.{} };

const goals_format = "roc-star-goals/1";
const GoalsWire = struct { format: []const u8, goals: []const []const u8 };

pub const BaselineExample = struct {
    name: []const u8,
    revision: []const u8,
    input_sha256: []const u8,
    observations: std.json.Value,
};
pub const BaselineEntry = struct {
    host_target: []const u8,
    profile: []const u8,
    metric_version: []const u8,
    examples: []const BaselineExample,
};
pub const Baseline = struct {
    format: []const u8,
    target: []const u8,
    entries: []const BaselineEntry,
};

pub const Health = extern struct {
    version: u64 = 1,
    attempted: u64 = 0,
    accepted: u64 = 0,
    rejected: u64 = 0,
    decode_rejected: u64 = 0,
    model_mode: u64 = 0,
    model_outside: u64 = 0,
    model_max_steps: u64 = 0,
    model_trace_bins: [model_histogram_bins]u64 = @splat(0),
    input_sequence: u64 = 0,
    input_length: u64 = 0,
    input_captured: u64 = 0,
    input_sha256: [32]u8 = @splat(0),
    input: [max_input_len]u8 = @splat(0),
    breadcrumb_sequence: u64 = 0,
    breadcrumb_length: u64 = 0,
    breadcrumb_truncated: u64 = 0,
    breadcrumb: [max_breadcrumb_len]u8 = @splat(0),
    observation_initialized: u64 = 0,
    observation_input_sequence: u64 = 0,
    observation_storage: [1024 * 1024]u8 align(64) = @splat(0),
    /// The exploration worker's goal tally, indexed like the inventory.
    goal_count: u64 = 0,
    goals: [max_goals]GoalRecord = @splat(.{}),
    /// Per-rule `Outside` rejection counters for `Model.step_target` (rule indices 0..63).
    model_outside_rules: [64]u64 = @splat(0),
    /// Unmatched `Star.mark!` / region names observed during exploration, for goal typo checks.
    unmatched_mark_count: u64 = 0,
    unmatched_mark_lengths: [64]u8 = @splat(0),
    unmatched_marks: [64][max_goal_name_bytes]u8 = undefined,
    /// Program counters in the executable, and how many of them libFuzzer was
    /// seen to read when its first input started (see coverage.zig).
    coverage_built: u64 = 0,
    coverage_read: u64 = 0,
    /// Set when a worst-case search came to judge its `--max-growth` limits,
    /// with the metrics it could not judge, separated by ", ".
    growth_reported: u64 = 0,
    growth_unjudged_length: u64 = 0,
    growth_unjudged: [160]u8 = @splat(0),
    /// What the input that runs has used of its `--timeout`.
    input_used: time_limit.Progress = .{},
    /// The most enabled events that one byte of a `Model.walk` chose among,
    /// recorded only when there were more than a byte can tell apart.
    walk_events_listed: u64 = 0,
};

pub const ModelSnapshot = struct {
    phase: u8,
    depth: u32,
    state: []const u8,
    event: []const u8,
    trace: []const u8,

    pub fn phaseName(self: ModelSnapshot) []const u8 {
        return switch (self.phase) {
            0 => "init",
            1 => "enabled",
            2 => "step",
            3 => "rule",
            4 => "walk_step",
            else => "unknown",
        };
    }
};

/// Parse a binary `"MSNP"` pre-step crash snapshot written via `suite_wire` /
/// in-process tag 28 into the `Health` breadcrumb region.
pub fn parseModelSnapshot(bytes: []const u8) ?ModelSnapshot {
    if (bytes.len < 21 or !std.mem.eql(u8, bytes[0..4], "MSNP")) return null;
    const phase = bytes[4];
    const depth = std.mem.readInt(u32, bytes[5..9], .little);
    const state_len = std.mem.readInt(u32, bytes[9..13], .little);
    const event_len = std.mem.readInt(u32, bytes[13..17], .little);
    const trace_len = std.mem.readInt(u32, bytes[17..21], .little);
    const total = @as(u64, 21) + state_len + event_len + trace_len;
    if (total > bytes.len) return null;
    const state_end = 21 + @as(usize, state_len);
    const event_end = state_end + @as(usize, event_len);
    const trace_end = event_end + @as(usize, trace_len);
    return .{
        .phase = phase,
        .depth = depth,
        .state = bytes[21..state_end],
        .event = bytes[state_end..event_end],
        .trace = bytes[event_end..trace_end],
    };
}

/// What one exploration process knows about one goal. `inputs` is written
/// last, so a record a killed writer left half made reads as not reached.
pub const GoalRecord = extern struct {
    inputs: u64 = 0,
    first_attempt: u64 = 0,
    first_length: u64 = 0,
    first_sha256: [32]u8 = @splat(0),
    witness_saved: u64 = 0,
};
var worker_health: ?*Health = null;
var worker_regions: ?*fuzz_regions.Reservoir = null;
var region_prng = std.Random.DefaultPrng.init(0xb4e3_72c9_da62_80f6);
var worker_leaks = true;
var goal_directory: ?[]const u8 = null;
var unmatched_cache: [64][max_goal_name_bytes]u8 = undefined;
var unmatched_cache_lens: [64]u8 = @splat(0);
var unmatched_cache_count: usize = 0;

/// Record an unmatched `Star.mark!` / region name into shared `Health` once per
/// distinct label per worker, so goal typo diagnostics incur zero hot-loop cost
/// for repeats.
pub fn healthUnmatchedMark(label: []const u8) void {
    const health = worker_health orelse return;
    if (label.len == 0 or label.len > max_goal_name_bytes) return;
    if (unmatched_cache_count >= 64) return;
    for (0..unmatched_cache_count) |i| {
        if (unmatched_cache_lens[i] == label.len and std.mem.eql(u8, unmatched_cache[i][0..unmatched_cache_lens[i]], label)) return;
    }
    const idx = unmatched_cache_count;
    @memcpy(unmatched_cache[idx][0..label.len], label);
    unmatched_cache_lens[idx] = @intCast(label.len);
    unmatched_cache_count = idx + 1;
    const shared_count = @atomicLoad(u64, &health.unmatched_mark_count, .acquire);
    if (shared_count < 64) {
        const slot: usize = @intCast(shared_count);
        @memcpy(health.unmatched_marks[slot][0..label.len], label);
        health.unmatched_mark_lengths[slot] = @intCast(label.len);
        @atomicStore(u64, &health.unmatched_mark_count, shared_count + 1, .release);
    }
}

/// Where the exploration worker keeps the first input that reaches each goal.
pub fn setGoalDirectory(path: []const u8) void {
    goal_directory = path;
}

/// Called once, at the exploration worker's first input.
pub fn healthCoverage(built: usize, read: usize) void {
    const health = worker_health orelse return;
    health.coverage_built = built;
    health.coverage_read = read;
}

/// Called once, at the end of a worst-case search, with the metrics whose
/// growth limit it could not judge.
pub fn healthGrowth(unjudged: []const u8) void {
    const health = worker_health orelse return;
    const length = @min(unjudged.len, health.growth_unjudged.len);
    @memcpy(health.growth_unjudged[0..length], unjudged[0..length]);
    health.growth_unjudged_length = length;
    @atomicStore(u64, &health.growth_reported, 1, .release);
}

pub fn healthGoalInventory(count: usize) void {
    const health = worker_health orelse return;
    health.goal_count = count;
}

fn goalWitnessPath(allocator: Allocator, directory: []const u8, index: usize) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/goal-{d}.bin", .{ directory, index });
}

/// Count a kept input toward each goal it reached. The first input to reach a
/// goal is its witness: its bytes are saved before the goal counts as reached,
/// so the supervisor can name them even if this process dies on a later input.
pub fn healthGoalsReached(indexes: []const u16, input: []const u8) void {
    const health = worker_health orelse return;
    for (indexes) |index| {
        const record = &health.goals[index];
        if (record.inputs == 0) {
            record.first_attempt = @atomicLoad(u64, &health.attempted, .monotonic);
            record.first_length = input.len;
            record.first_sha256 = health.input_sha256;
            if (goal_directory) |directory| {
                var buffer: [4200]u8 = undefined;
                var fixed = std.heap.FixedBufferAllocator.init(&buffer);
                if (goalWitnessPath(fixed.allocator(), directory, index)) |path| {
                    record.witness_saved = @intFromBool(if (atomicWrite(std.heap.c_allocator, path, input)) |_| true else |_| false);
                } else |_| {}
            }
        }
        _ = @atomicRmw(u64, &record.inputs, .Add, 1, .release);
    }
}

pub fn workerLeakDetection() bool {
    return worker_leaks;
}

/// Native observation state has fixed owned arrays, so the same bytes can be
/// inspected by the supervisor after the writer crashes or is killed.
pub fn sharedObservation(comptime T: type) ?*T {
    comptime {
        if (@sizeOf(T) > 1024 * 1024 or @alignOf(T) > 64) @compileError("observation engine exceeds shared storage");
    }
    const health = worker_health orelse return null;
    health.observation_initialized = 1;
    return @ptrCast(@alignCast(&health.observation_storage));
}

/// Call immediately after resetting shared observation state for this input.
/// A timeout before reset must not associate the previous input's trace with
/// the newly captured bytes.
pub fn healthObservationReady() void {
    const health = worker_health orelse return;
    health.observation_input_sequence = @atomicLoad(u64, &health.input_sequence, .acquire);
}

const fileno = native.fileno;
extern "c" fn fsync(c_int) c_int;
extern "c" fn mkstemp([*:0]u8) c_int;
const umask = std.c.umask;
const fchmod = std.c.fchmod;
extern "c" fn mkdtemp([*:0]u8) ?[*:0]u8;
extern "c" fn fdopen(c_int, [*:0]const u8) ?*std.c.FILE;
extern "c" fn fflush(?*std.c.FILE) c_int;
extern "c" fn ferror(*std.c.FILE) c_int;

fn io() std.Io {
    std.Io.Threaded.global_single_threaded.allocator = std.heap.c_allocator;
    return std.Io.Threaded.global_single_threaded.io();
}

fn writeFd(fd: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = native.write(fd, left.ptr, left.len);
        if (n <= 0) return;
        left = left[@intCast(n)..];
    }
}

fn fail(message: []const u8) noreturn {
    writeFd(2, "roc-star: ");
    writeFd(2, message);
    writeFd(2, "\n");
    std.c._exit(2);
}

/// The option `parseOptions` did not recognise, for the error message.
var unknown_option: ?[]const u8 = null;

/// Set when the user, or the system, asks this command to stop. The child that
/// runs gets the same request, and no other child is started.
var stop_asked = false;
pub const interrupted_exit = 130;
const interrupted_reason = "it was interrupted, so what was left was not checked";
/// How long a child that is asked to stop may take before it is ended.
const interrupt_grace_ms = 2000;

fn markInterrupted() callconv(.c) void {
    @atomicStore(bool, &stop_asked, true, .release);
}

fn onInterrupt(_: std.c.SIG) callconv(.c) void {
    markInterrupted();
}

fn wasInterrupted() bool {
    return @atomicLoad(bool, &stop_asked, .acquire);
}

/// A suite takes the request itself and ends its workers.
fn installInterrupt() void {
    if (suite_wire.active()) return;
    if (native.windows) return native.star_interrupt(&markInterrupted);
    var action: std.c.Sigaction = .{ .handler = .{ .handler = &onInterrupt }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&action.mask);
    _ = std.c.sigaction(.INT, &action, null);
    _ = std.c.sigaction(.TERM, &action, null);
}

/// End the command with what it returned. An error that comes after an
/// interrupt is most likely the interrupt's own.
fn finish(result: anyerror!u8) noreturn {
    const code = result catch |err| {
        if (wasInterrupted()) endInterrupted();
        failError(err);
    };
    std.c._exit(if (code == 2 and wasInterrupted()) interrupted_exit else code);
}

fn endInterrupted() noreturn {
    writeFd(2, "roc-star: interrupted; what was left was not checked\n");
    std.c._exit(interrupted_exit);
}

fn failError(err: anyerror) noreturn {
    if (err == error.UnknownQualityOption) if (unknown_option) |arg| {
        var buffer: [1024]u8 = undefined;
        const renamed: []const u8 = if (std.mem.startsWith(u8, arg, "--artifact-dir")) " (run, check and accept write their evidence to --report-dir=DIR)" else "";
        fail(std.fmt.bufPrint(&buffer, "unknown option {s}{s}; TARGET --help lists the options", .{ arg, renamed }) catch "unknown option");
    };
    if (err == error.CannotSizeSharedHealth or err == error.CannotWriteTemporaryFile) fail("cannot write the report: the disk that holds it may be full");
    if (err == error.AllowIncreaseAppliesOnlyToAccept) fail("--allow-increase applies only to accept: check and run never change the baseline");
    fail(@errorName(err));
}

fn json(allocator: Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{});
}

fn readFile(allocator: Allocator, path: []const u8, limit: usize) ![]u8 {
    const stat = try std.Io.Dir.cwd().statFile(io(), path, .{});
    if (stat.size > limit) return error.FileTooBig;
    const bytes = try allocator.alloc(u8, @intCast(stat.size));
    errdefer allocator.free(bytes);
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const file = native.fopen(path_z.ptr, "rb") orelse return error.CannotReadFile;
    defer _ = std.c.fclose(file);
    if (std.c.fread(bytes.ptr, 1, bytes.len, file) != bytes.len or ferror(file) != 0) return error.CannotReadFile;
    // Detect growth as well as truncation between stat and read.
    var extra: [1]u8 = undefined;
    if (std.c.fread(&extra, 1, 1, file) != 0) return error.FileChanged;
    return bytes;
}

fn writeFile(allocator: Allocator, path: []const u8, bytes: []const u8) !void {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const file = native.fopen(path_z.ptr, "wb") orelse return error.CannotCreateFile;
    var open = true;
    defer if (open) {
        _ = std.c.fclose(file);
    };
    if (std.c.fwrite(bytes.ptr, 1, bytes.len, file) != bytes.len or fflush(file) != 0) return error.CannotWriteFile;
    open = false;
    if (std.c.fclose(file) != 0) return error.CannotWriteFile;
}

/// Stage beside the destination, flush, and rename only the completed bytes.
/// A failed write, flush or rename leaves the previous destination untouched.
pub fn atomicWrite(allocator: Allocator, path: []const u8, bytes: []const u8) !void {
    if (native.windows) {
        var temp = try std.Io.Dir.cwd().createFileAtomic(io(), path, .{ .replace = true });
        defer temp.deinit(io());
        try temp.file.writeStreamingAll(io(), bytes);
        try temp.file.sync(io());
        return temp.replace(io());
    }
    const temporary = try std.fmt.allocPrintSentinel(allocator, "{s}.tmp-XXXXXX", .{path}, 0);
    defer allocator.free(temporary);
    const fd = mkstemp(temporary.ptr);
    if (fd < 0) return error.CannotCreateTemporaryFile;
    defer _ = std.c.unlink(temporary.ptr);
    // mkstemp creates the file 0600; give it the mode a plain create would.
    const mask = umask(0o022);
    _ = umask(mask);
    _ = fchmod(fd, 0o666 & ~mask);
    const file = fdopen(fd, "wb") orelse {
        _ = std.c.close(fd);
        return error.CannotCreateTemporaryFile;
    };
    var open = true;
    defer if (open) {
        _ = std.c.fclose(file);
    };
    if (std.c.fwrite(bytes.ptr, 1, bytes.len, file) != bytes.len or fflush(file) != 0 or fsync(fd) != 0) return error.CannotWriteTemporaryFile;
    open = false;
    if (std.c.fclose(file) != 0) return error.CannotWriteTemporaryFile;
    try std.Io.Dir.rename(.cwd(), temporary, .cwd(), path, io());
}

fn hashBytes(bytes: []const u8) ![32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn hash(allocator: Allocator, bytes: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return allocator.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

pub fn baselinePath(allocator: Allocator, target: []const u8, override: ?[]const u8) ![]const u8 {
    if (override) |path| {
        if (path.len == 0) return error.EmptyBaselinePath;
        return allocator.dupe(u8, path);
    }
    if (target.len == 0) return error.InvalidTargetNameForBaseline;
    const path = try baselineFileName(allocator, target);
    // Linux and macOS allow most characters, and an earlier release used the
    // name as it was there. Go on with a baseline that was accepted that way.
    if (!native.windows and std.mem.indexOfAny(u8, target, "/\x00") == null) {
        const plain = try std.fmt.allocPrint(allocator, "{s}" ++ baseline_suffix, .{target});
        if (!std.mem.eql(u8, plain, path) and !fileExists(path) and fileExists(plain)) {
            allocator.free(path);
            return plain;
        }
        allocator.free(plain);
    }
    return path;
}

fn fileExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io(), path, .{}) catch return false;
    return true;
}

const baseline_suffix = "_baseline.json";

/// A target's name as a file name that every system accepts, so a baseline can
/// be committed on one and read on another. Characters that some system
/// refuses become `%XX`, and so does a `%` that would read as one of those; a
/// name with none of them is unchanged.
fn baselineFileName(allocator: Allocator, target: []const u8) ![]const u8 {
    var name: std.ArrayList(u8) = .empty;
    errdefer name.deinit(allocator);
    for (target, 0..) |byte, i| {
        const escape = switch (byte) {
            0...0x1f, 0x7f, '<', '>', ':', '"', '/', '\\', '|', '?', '*' => true,
            '%' => i + 2 < target.len and std.ascii.isHex(target[i + 1]) and std.ascii.isHex(target[i + 2]),
            else => false,
        };
        if (escape) try name.print(allocator, "%{X:0>2}", .{byte}) else try name.append(allocator, byte);
    }
    // File systems stop at 255 bytes. A hash of the whole name keeps two long
    // names apart.
    const longest = 255 - baseline_suffix.len;
    if (name.items.len > longest) {
        var end: usize = longest - 17;
        while (end > 0 and name.items[end] & 0xc0 == 0x80) end -= 1;
        name.shrinkRetainingCapacity(end);
        const digest = try hashBytes(target);
        try name.print(allocator, "~{s}", .{std.fmt.bytesToHex(digest[0..8].*, .lower)});
    }
    try name.appendSlice(allocator, baseline_suffix);
    return name.toOwnedSlice(allocator);
}

pub fn hostTarget() []const u8 {
    return switch (builtin.os.tag) {
        .macos => "arm64mac",
        .linux => "x64musl",
        .windows => "x64win",
        else => @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag),
    };
}

/// Compare JSON structurally: object key order is not evidence; array order is.
pub fn jsonEqual(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |v| v == b.bool,
        .integer => |v| v == b.integer,
        .float => |v| v == b.float,
        .number_string => |v| std.mem.eql(u8, v, b.number_string),
        .string => |v| std.mem.eql(u8, v, b.string),
        .array => |v| blk: {
            if (v.items.len != b.array.items.len) break :blk false;
            for (v.items, b.array.items) |left, right| if (!jsonEqual(left, right)) break :blk false;
            break :blk true;
        },
        .object => |v| blk: {
            if (v.count() != b.object.count()) break :blk false;
            var it = v.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!jsonEqual(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

/// The statistics an accepted baseline holds as ceilings: for each, a lower
/// value for the same input and regions means less allocator work or less
/// memory held. `deallocs` is recorded but not compared. It follows from
/// three that are (entry_live_allocs + allocs = exit_live_allocs + deallocs),
/// and on its own a higher count can be an improvement: a region that frees
/// memory it was given.
pub const ceiling_statistics = [_][]const u8{ "allocs", "reallocs", "requested_bytes", "peak_live_bytes", "entry_live_allocs", "entry_live_bytes", "exit_live_allocs", "exit_live_bytes" };

/// One statistic of one region whose observed value differs from its
/// accepted ceiling.
pub const StatisticChange = struct {
    example: []const u8,
    region: []const u8,
    region_id: u64,
    statistic: []const u8,
    accepted: u64,
    observed: u64,
};

/// An example whose accepted ceilings no longer apply, or that has none.
pub const ExampleChange = struct {
    example: []const u8,
    /// `new`, `removed`, `revision`, `input`, `regions` or `metric_version`.
    reason: []const u8,
    detail: []const u8,
};

/// How the observations of `check`, `run` or `accept` compare with the
/// accepted entry for this host and profile.
pub const Comparison = struct {
    /// Values above their ceiling: a finding for `check` and `run`, and
    /// what `accept` refuses to raise without `--allow-increase`.
    exceeded: []const StatisticChange = &.{},
    /// Values below their ceiling: `accept` lowers the ceiling to them.
    improved: []const StatisticChange = &.{},
    /// Examples whose inventory, revision, input or regions changed, so
    /// `accept` records them afresh.
    changed_examples: []const ExampleChange = &.{},
    /// The command that acts on this comparison, when one is needed.
    next_command: ?[]const u8 = null,

    pub fn status(self: Comparison) []const u8 {
        if (self.exceeded.len != 0) return "exceeded";
        if (self.changed_examples.len != 0) return "changed";
        if (self.improved.len != 0) return "improved";
        return "matched";
    }
};

fn regionName(region: std.json.Value) []const u8 {
    if (region != .object) return "?";
    const name = region.object.get("name") orelse return "?";
    return if (name == .string) name.string else "?";
}

/// Why two region inventories are not the same, or null when every region
/// has the same identity and both hold every compared statistic.
fn regionDifference(allocator: Allocator, accepted: std.json.Value, observed: std.json.Value) !?[]const u8 {
    if (accepted != .array or observed != .array) return "the observations are not a region list";
    const a = accepted.array.items;
    const b = observed.array.items;
    if (a.len != b.len) return try std.fmt.allocPrint(allocator, "{d} regions, accepted {d}", .{ b.len, a.len });
    for (a, b, 1..) |old, new, index| {
        if (old != .object or new != .object) return "the observations are not a region list";
        inline for (.{ "id", "parent_id", "name", "occurrence" }) |key| {
            const left = old.object.get(key) orelse return try std.fmt.allocPrint(allocator, "accepted region {d} has no {s}", .{ index, key });
            const right = new.object.get(key) orelse return try std.fmt.allocPrint(allocator, "region {d} has no {s}", .{ index, key });
            if (!jsonEqual(left, right)) return try std.fmt.allocPrint(allocator, "region {d} is {s}, accepted {s}", .{ index, regionName(new), regionName(old) });
        }
        const old_stats = old.object.get("stats") orelse return try std.fmt.allocPrint(allocator, "accepted region {d} has no statistics", .{index});
        const new_stats = new.object.get("stats") orelse return try std.fmt.allocPrint(allocator, "region {d} has no statistics", .{index});
        for (ceiling_statistics) |key| {
            if (unsignedField(old_stats, key) == null) return try std.fmt.allocPrint(allocator, "accepted region {d} has no {s}", .{ index, key });
            if (unsignedField(new_stats, key) == null) return try std.fmt.allocPrint(allocator, "region {d} has no {s}", .{ index, key });
        }
    }
    return null;
}

fn findExample(examples: []const BaselineExample, name: []const u8) ?BaselineExample {
    for (examples) |example| if (std.mem.eql(u8, example.name, name)) return example;
    return null;
}

/// Compare observations with an accepted entry, example by example. An
/// example compares statistic by statistic only when its name, revision,
/// input digest, region inventory and metric version are the accepted ones;
/// otherwise its ceilings describe another measurement and it is listed in
/// `changed_examples`.
pub fn compareEntries(allocator: Allocator, accepted: BaselineEntry, observed: BaselineEntry) !Comparison {
    var exceeded: std.ArrayList(StatisticChange) = .empty;
    var improved: std.ArrayList(StatisticChange) = .empty;
    var changed: std.ArrayList(ExampleChange) = .empty;
    const same_metric = std.mem.eql(u8, accepted.metric_version, observed.metric_version);
    for (observed.examples) |example| {
        const old = findExample(accepted.examples, example.name) orelse {
            try changed.append(allocator, .{ .example = example.name, .reason = "new", .detail = "not in the baseline" });
            continue;
        };
        if (!same_metric) {
            try changed.append(allocator, .{ .example = example.name, .reason = "metric_version", .detail = try std.fmt.allocPrint(allocator, "metric version {s}, accepted {s}", .{ observed.metric_version, accepted.metric_version }) });
        } else if (!std.mem.eql(u8, old.revision, example.revision)) {
            try changed.append(allocator, .{ .example = example.name, .reason = "revision", .detail = try std.fmt.allocPrint(allocator, "revision {s}, accepted {s}", .{ example.revision, old.revision }) });
        } else if (!std.mem.eql(u8, old.input_sha256, example.input_sha256)) {
            try changed.append(allocator, .{ .example = example.name, .reason = "input", .detail = "its input changed" });
        } else if (try regionDifference(allocator, old.observations, example.observations)) |detail| {
            try changed.append(allocator, .{ .example = example.name, .reason = "regions", .detail = detail });
        } else for (old.observations.array.items, example.observations.array.items) |old_region, new_region| {
            const old_stats = old_region.object.get("stats").?;
            const new_stats = new_region.object.get("stats").?;
            for (ceiling_statistics) |key| {
                const ceiling = unsignedField(old_stats, key).?;
                const value = unsignedField(new_stats, key).?;
                if (value == ceiling) continue;
                const change = StatisticChange{ .example = example.name, .region = regionName(new_region), .region_id = unsignedField(new_region, "id") orelse 0, .statistic = key, .accepted = ceiling, .observed = value };
                try (if (value > ceiling) &exceeded else &improved).append(allocator, change);
            }
        }
    }
    for (accepted.examples) |old| {
        if (findExample(observed.examples, old.name) == null) try changed.append(allocator, .{ .example = old.name, .reason = "removed", .detail = "no longer declared" });
    }
    return .{ .exceeded = exceeded.items, .improved = improved.items, .changed_examples = changed.items };
}

/// Every example of a first acceptance is new.
fn newExamples(allocator: Allocator, entry: BaselineEntry) ![]const ExampleChange {
    const changes = try allocator.alloc(ExampleChange, entry.examples.len);
    for (changes, entry.examples) |*change, example| change.* = .{ .example = example.name, .reason = "new", .detail = "not in the baseline" };
    return changes;
}

fn validateExamples(examples: []const Example) !void {
    if (examples.len > 4096) return error.TooManyExamples;
    for (examples, 0..) |example, index| {
        if (example.name.len == 0 or example.revision.len == 0 or example.bytes.len > max_input_len) return error.InvalidExample;
        for (examples[0..index]) |other| if (std.mem.eql(u8, example.name, other.name)) return error.DuplicateExampleName;
    }
}

fn validateGoals(goals: []const []const u8) !void {
    if (goals.len > max_goals) return error.TooManyGoals;
    for (goals, 0..) |goal, index| {
        if (goal.len == 0 or goal.len > max_goal_name_bytes) return error.InvalidGoalName;
        for (goals[0..index]) |other| if (std.mem.eql(u8, goal, other)) return error.DuplicateGoalName;
    }
}

fn baselineLoad(allocator: Allocator, path: []const u8, target: []const u8) !?Baseline {
    _ = std.Io.Dir.cwd().statFile(io(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const bytes = try readFile(allocator, path, max_json_len);
    const parsed = try std.json.parseFromSlice(Baseline, allocator, bytes, .{ .allocate = .alloc_always });
    const baseline = parsed.value;
    if (!std.mem.eql(u8, baseline.format, baseline_format)) return error.UnsupportedBaselineFormat;
    if (!std.mem.eql(u8, baseline.target, target)) return error.BaselineTargetMismatch;
    for (baseline.entries, 0..) |entry, index| {
        if (entry.host_target.len == 0 or entry.profile.len == 0) return error.InvalidBaselineEntry;
        for (baseline.entries[0..index]) |other| {
            if (std.mem.eql(u8, entry.host_target, other.host_target) and std.mem.eql(u8, entry.profile, other.profile)) return error.DuplicateBaselineEntry;
        }
    }
    return baseline;
}

pub fn replaceEntry(allocator: Allocator, prior: ?Baseline, target: []const u8, entry: BaselineEntry) !Baseline {
    var entries: std.ArrayList(BaselineEntry) = .empty;
    var found = false;
    if (prior) |baseline| for (baseline.entries) |old| {
        if (std.mem.eql(u8, old.host_target, entry.host_target) and std.mem.eql(u8, old.profile, entry.profile)) {
            try entries.append(allocator, entry);
            found = true;
        } else try entries.append(allocator, old);
    };
    if (!found) try entries.append(allocator, entry);
    return .{ .format = baseline_format, .target = target, .entries = try entries.toOwnedSlice(allocator) };
}

const HealthMode = enum { attach, ordinary, with_regions };
const ExplorationHealth = extern struct { health: Health, regions: fuzz_regions.Reservoir };
pub const HealthMapping = struct {
    health: *Health,
    regions: ?*fuzz_regions.Reservoir,
    /// The file, where this process made it.
    scratch: ?[]const u8 = null,

    /// Whatever is worth keeping has been copied out of the memory, so its
    /// file, of some megabytes for each input, goes too.
    pub fn unmap(self: HealthMapping) void {
        const size: usize = if (self.regions != null) @sizeOf(ExplorationHealth) else @sizeOf(Health);
        if (native.windows) native.star_unmap(self.health) else _ = std.c.munmap(@ptrCast(@alignCast(self.health)), size);
        if (self.scratch) |path| std.Io.Dir.cwd().deleteFile(io(), path) catch {};
    }
};

/// Create and map a shared `Health` file owned by the supervisor process.
pub fn createHealth(allocator: Allocator, path: []const u8) !HealthMapping {
    return mapHealth(allocator, path, .ordinary);
}

fn mapHealth(allocator: Allocator, path: []const u8, mode: HealthMode) !HealthMapping {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const file = native.fopen(path_z.ptr, if (mode == .attach) "r+b" else "w+b") orelse return error.CannotOpenSharedHealth;
    // A file that did not get its room must not go on filling the disk. It is
    // closed first, for Windows removes no open file.
    errdefer if (mode != .attach) std.Io.Dir.cwd().deleteFile(io(), path) catch {};
    defer _ = std.c.fclose(file);
    const fd = fileno(file);
    const size: usize = if (mode == .attach) blk: {
        const length = if (native.windows) native._lseeki64(fd, 0, 2) else std.c.lseek(fd, 0, std.c.SEEK.END);
        if (length < 0) return error.CannotSizeSharedHealth;
        break :blk switch (length) {
            @sizeOf(Health) => @sizeOf(Health),
            @sizeOf(ExplorationHealth) => @sizeOf(ExplorationHealth),
            else => return error.UnsupportedSharedHealth,
        };
    } else if (mode == .with_regions) @sizeOf(ExplorationHealth) else @sizeOf(Health);
    const ptr = if (native.windows) native.star_map(fd, size) orelse return error.CannotMapSharedHealth else blk: {
        // A file that is only given a length has no room on the disk yet, and
        // a write to its mapping would end the process when there is none.
        if (mode != .attach) {
            const zeros: [64 * 1024]u8 = @splat(0);
            var left = size;
            while (left != 0) {
                const count = @min(left, zeros.len);
                if (std.c.fwrite(&zeros, 1, count, file) != count) return error.CannotSizeSharedHealth;
                left -= count;
            }
            if (native.fflush(file) != 0) return error.CannotSizeSharedHealth;
        }
        const view = std.c.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (view == std.c.MAP_FAILED) return error.CannotMapSharedHealth;
        break :blk view;
    };
    const health: *Health = @ptrCast(@alignCast(ptr));
    const regions: ?*fuzz_regions.Reservoir = if (size == @sizeOf(ExplorationHealth)) blk: {
        const extended: *ExplorationHealth = @fieldParentPtr("health", health);
        break :blk &extended.regions;
    } else null;
    const mapping: HealthMapping = .{ .health = health, .regions = regions, .scratch = if (mode == .attach) null else path };
    errdefer mapping.unmap();
    if (mode == .attach) {
        if (health.version != 1) return error.UnsupportedSharedHealth;
    } else {
        health.* = .{};
        if (regions) |collector| collector.* = .{};
    }
    return mapping;
}

/// Attach only in a worker, and once: from then on both processes hold the
/// memory, so the file is removed at once and is not left behind if they are
/// killed. Windows keeps a mapped file, and there the supervisor removes it.
pub fn attachHealth(path: []const u8) !void {
    const mapping = try mapHealth(std.heap.c_allocator, path, .attach);
    if (!native.windows) std.Io.Dir.cwd().deleteFile(io(), path) catch {};
    worker_health = mapping.health;
    worker_regions = mapping.regions;
    time_limit.progress = &mapping.health.input_used;
}

/// Detach inherited shared supervisor mappings inside a forked probe child.
pub fn detachForProbeChild() void {
    worker_health = null;
    worker_regions = null;
}

/// Only suite exploration maps a region inventory. The caller has checked
/// that this input was accepted and completed every region.
pub fn healthObserveRegions(engine: *const observation.Engine) void {
    const regions = worker_regions orelse return;
    regions.observe(engine, region_prng.random());
}

fn emitRegionSummaries(collector: ?*const fuzz_regions.Reservoir) void {
    const regions = collector orelse return;
    const interrupted = regions.interrupted();
    if (regions.accepted_inputs == 0 and !interrupted) return;
    var rows: [fuzz_regions.region_capacity]fuzz_regions.Summary = undefined;
    for (std.enums.values(fuzz_regions.Scope)) |scope| {
        suite_wire.emit(.fuzz_region_summary, .{
            .scope_kind = @tagName(scope),
            .regions = regions.summaries(scope, &rows),
            .accepted_inputs = regions.accepted_inputs,
            .dropped_observations = regions.dropped_observations,
            .interrupted_capture = interrupted,
        });
    }
}

pub fn healthAttempt(input: []const u8) void {
    const health = worker_health orelse return;
    _ = @atomicRmw(u64, &health.input_sequence, .Add, 1, .acq_rel);
    _ = @atomicRmw(u64, &health.breadcrumb_sequence, .Add, 1, .acq_rel);
    health.breadcrumb_length = 0;
    health.breadcrumb_truncated = 0;
    _ = @atomicRmw(u64, &health.breadcrumb_sequence, .Add, 1, .release);
    _ = @atomicRmw(u64, &health.attempted, .Add, 1, .monotonic);
    const captured = @min(input.len, health.input.len);
    health.input_length = input.len;
    health.input_captured = captured;
    std.crypto.hash.sha2.Sha256.hash(input, &health.input_sha256, .{});
    @memcpy(health.input[0..captured], input[0..captured]);
    _ = @atomicRmw(u64, &health.input_sequence, .Add, 1, .release);
}

pub fn healthFinish(accepted: bool) void {
    healthFinishStatus(if (accepted) 0 else 2);
}

pub fn healthFinishStatus(status: u8) void {
    const health = worker_health orelse return;
    if (RejectReason.fromStatus(status).isDecodeFailure()) _ = @atomicRmw(u64, &health.decode_rejected, .Add, 1, .monotonic);
    _ = @atomicRmw(u64, if (status == 0) &health.accepted else &health.rejected, .Add, 1, .release);
}

/// Exact counts for short traces and eight buckets per doubling thereafter.
pub fn healthModel(tag: u8, steps: u32) void {
    const health = worker_health orelse return;
    const mode: u64 = switch (tag) {
        24 => 1,
        25 => 2,
        26, 27 => 3,
        else => return,
    };
    health.model_mode = mode;
    if (tag == 27) {
        _ = @atomicRmw(u64, &health.model_outside, .Add, 1, .monotonic);
        if (steps < health.model_outside_rules.len) {
            _ = @atomicRmw(u64, &health.model_outside_rules[steps], .Add, 1, .monotonic);
        }
        return;
    }
    health.model_max_steps = @max(health.model_max_steps, steps);
    const bin: usize = if (steps < 64) steps else blk: {
        const level = std.math.log2_int(u32, steps);
        const shift: u5 = @intCast(level - 3);
        break :blk 64 + (@as(usize, level) - 6) * 8 + ((steps >> shift) & 7);
    };
    health.model_trace_bins[@min(bin, model_histogram_bins - 1)] += 1;
}

/// A walk stood in a state with more enabled events than one byte can choose.
pub fn healthWalkChoices(listed: u32) void {
    const health = worker_health orelse return;
    health.walk_events_listed = @max(health.walk_events_listed, listed);
}

fn emitModelStats(health: *const Health) void {
    if (!suite_wire.active()) return;
    const mode = switch (health.model_mode) {
        1 => "walk_fuzz",
        2 => "apply_fuzz",
        3 => "step_fuzz",
        else => return,
    };
    const Bin = struct { minimum: u64, inputs: u64 };
    var bins: [model_histogram_bins]Bin = undefined;
    var used: usize = 0;
    for (health.model_trace_bins, 0..) |inputs, i| {
        if (inputs == 0) continue;
        const minimum: u64 = if (i < 64) i else (8 + @as(u64, (i - 64) % 8)) << @as(u6, @intCast(3 + (i - 64) / 8));
        bins[used] = .{ .minimum = minimum, .inputs = inputs };
        used += 1;
    }
    suite_wire.emit(.model_fuzz, .{ .mode = mode, .outside = health.model_outside, .max_trace = health.model_max_steps, .bins = bins[0..used] });
}

/// Bounded original-run evidence. Diagnostic replay must use a separate record.
pub fn breadcrumb(bytes: []const u8) void {
    const health = worker_health orelse return;
    _ = @atomicRmw(u64, &health.breadcrumb_sequence, .Add, 1, .acq_rel);
    const captured = @min(bytes.len, health.breadcrumb.len);
    health.breadcrumb_length = captured;
    health.breadcrumb_truncated = @intFromBool(bytes.len > captured);
    @memcpy(health.breadcrumb[0..captured], bytes[0..captured]);
    _ = @atomicRmw(u64, &health.breadcrumb_sequence, .Add, 1, .release);
}

pub fn breadcrumbAppend(bytes: []const u8) void {
    const health = worker_health orelse return;
    _ = @atomicRmw(u64, &health.breadcrumb_sequence, .Add, 1, .acq_rel);
    defer _ = @atomicRmw(u64, &health.breadcrumb_sequence, .Add, 1, .release);
    const used: usize = @intCast(health.breadcrumb_length);
    const offset = if (used == 0) 1 else used;
    if (offset + bytes.len + 1 > health.breadcrumb.len) {
        health.breadcrumb_truncated = 1;
        return;
    }
    if (used == 0) health.breadcrumb[0] = '[' else health.breadcrumb[used - 1] = ',';
    @memcpy(health.breadcrumb[offset..][0..bytes.len], bytes);
    health.breadcrumb[offset + bytes.len] = ']';
    health.breadcrumb_length = offset + bytes.len + 1;
}

const ChildResult = struct {
    exit_code: ?u8 = null,
    signal: ?u32 = null,
    timed_out: bool = false,
    fn passed(self: ChildResult) bool {
        return !self.timed_out and self.signal == null and self.exit_code == 0;
    }

    fn status(self: ChildResult) ?exit_cause.Status {
        if (self.exit_code) |code| return .{ .exit = code };
        const raw = self.signal orelse return null;
        if (raw == 0) return null;
        return if (native.windows) .{ .exit = raw } else .{ .signal = raw };
    }
};

const LogSpan = struct {
    path: []const u8 = "run.log",
    offset: u64 = 0,
    length: u64 = 0,
};

fn logSize(path: []const u8) !u64 {
    return (std.Io.Dir.cwd().statFile(io(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    }).size;
}

/// The lines the host and libFuzzer write about a failure, weakest first: a
/// log can hold more than one, and the last here names the failure best. The
/// host never lets text of the program under test start a line, so what the
/// program prints is not taken for one of these.
const host_signs = [_][2][]const u8{
    .{ "[roc-star invalid observation]", "invalid_observation" },
    .{ "[roc-star observation failure]", "invalid_observation" },
    .{ "[roc-star trace violation]", "trace_violation" },
    .{ "[roc-star budget exceeded]", "performance_budget" },
    .{ "[roc crashed]", "roc_crash" },
    .{ "[roc expect failed]", "assertion" },
    .{ "[roc-star leak]", "leak" },
    .{ "[roc-star out of memory]", "oom" },
    .{ memory_limit.mark, "oom" },
    .{ time_limit.mark, "timeout" },
};
/// After `==PID== `.
const engine_signs = [_][2][]const u8{
    // A Roc crash in `raw` ends in an abort, which libFuzzer reports so too.
    .{ "ERROR: libFuzzer: deadly signal", "native_crash" },
};
/// libFuzzer goes by the clock, and by the memory of the whole process, so its
/// own limits prove nothing about an input.
const engine_memory = "ERROR: libFuzzer: out-of-memory";
const engine_timeout = "ERROR: libFuzzer: timeout after ";

/// What libFuzzer said on this line, after the process id it starts with.
fn engineLine(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "==")) return null;
    const digits = std.mem.indexOfNone(u8, line[2..], "0123456789") orelse return null;
    if (digits == 0 or !std.mem.startsWith(u8, line[2 + digits ..], "== ")) return null;
    return line[2 + digits + 3 ..];
}

/// What a child's log says about how it ended.
const LogSigns = struct {
    kind: ?[]const u8 = null,
    strength: usize = 0,
    /// libFuzzer ended because the process was asked to stop.
    interrupted: bool = false,
    /// libFuzzer had run the whole saved corpus.
    corpus_read: bool = false,
    /// The input was given up before it had used its time.
    held: ?time_limit.Progress = null,
    /// The process passed the memory limit, and no input is known to have.
    memory: ?memory_limit.Unclear = null,
    /// It had passed the limit before its first input.
    memory_start: ?memory_limit.Start = null,
    engine_memory: bool = false,

    fn read(self: *LogSigns, line: []const u8) void {
        if (engineLine(line)) |said| {
            if (std.mem.startsWith(u8, said, "libFuzzer: run interrupted")) self.interrupted = true;
            if (valueAfter(said, engine_timeout)) |after| if (self.held == null) {
                const seconds = std.fmt.parseInt(u64, after[0 .. std.mem.indexOfScalar(u8, after, ' ') orelse after.len], 10) catch 0;
                self.held = .{ .cpu_ms = time_limit.unknown, .wall_ms = seconds *| 1000 };
            };
            if (std.mem.startsWith(u8, said, engine_memory)) self.engine_memory = true;
            for (engine_signs, [_]usize{1}) |sign, strength| if (std.mem.startsWith(u8, said, sign[0])) self.note(sign[1], strength);
            return;
        }
        if (std.mem.startsWith(u8, line, "#") and std.mem.indexOf(u8, line, "\tINITED ") != null) self.corpus_read = true;
        if (time_limit.readHeld(line)) |used| self.held = used;
        if (memory_limit.readUnclear(line)) |used| self.memory = used;
        if (memory_limit.readStart(line)) |used| self.memory_start = used;
        for (host_signs, 2..) |sign, strength| if (std.mem.startsWith(u8, line, sign[0])) self.note(sign[1], strength);
    }

    fn note(self: *LogSigns, kind: []const u8, strength: usize) void {
        if (strength <= self.strength) return;
        self.kind = kind;
        self.strength = strength;
    }
};

/// Stream only this child's span, line by line. Only the start of a long line
/// is kept, and every sign is in it.
fn readSigns(allocator: Allocator, path: []const u8, span: LogSpan) !LogSigns {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const file = native.fopen(path_z.ptr, "rb") orelse return error.CannotReadLog;
    defer _ = std.c.fclose(file);
    var buffer: [64 * 1024]u8 = undefined;
    var line: [128]u8 = undefined;
    var used: usize = 0;
    var signs: LogSigns = .{};
    var consumed: u64 = 0;
    while (consumed < span.length) {
        const wanted: usize = @intCast(@min(buffer.len, span.length - consumed));
        const got = native.pread(fileno(file), &buffer, wanted, @intCast(span.offset + consumed));
        if (got <= 0) return error.CannotReadLog;
        for (buffer[0..@intCast(got)]) |byte| {
            if (byte == '\n') {
                signs.read(line[0..used]);
                used = 0;
            } else if (used < line.len) {
                line[used] = byte;
                used += 1;
            }
        }
        consumed += @intCast(got);
    }
    signs.read(line[0..used]);
    return signs;
}

/// How a child ended, and what that is evidence of.
const ChildEnd = struct {
    cause: enum {
        passed,
        /// The program under test failed, which `kind` names.
        failed,
        /// Something outside ended it, so it proves nothing.
        stopped,
        /// The host itself could not go on, and said why.
        host,
    },
    kind: ?[]const u8 = null,
    signs: LogSigns = .{},
    timed_out: bool = false,
    interrupted: bool = false,

    fn of(termination: ChildResult, signs: LogSigns) ChildEnd {
        if (termination.passed()) return .{ .cause = .passed, .signs = signs };
        // What the engine says while it writes such an input down is no failure.
        if (signs.held != null or signs.memory != null or signs.memory_start != null or signs.engine_memory) return .{ .cause = .stopped, .signs = signs };
        // A failure that was written down stands, whatever ended the process.
        if (signs.kind) |kind| return .{ .cause = .failed, .kind = kind, .signs = signs };
        if (wasInterrupted()) return .{ .cause = .stopped, .signs = signs, .interrupted = true };
        // The process judges its input itself (time_limit.zig), long before the
        // supervisor gives up waiting for it.
        if (termination.timed_out) return .{ .cause = .stopped, .signs = signs, .timed_out = true };
        if (signs.interrupted) return .{ .cause = .stopped, .signs = signs };
        if (termination.exit_code == 2) return .{ .cause = .host, .kind = "infrastructure_error", .signs = signs };
        return switch (exit_cause.cause(termination.status(), false)) {
            .clean => unreachable,
            .target => .{ .cause = .failed, .kind = if (termination.exit_code == exit_cause.engine_failure) "unknown" else "native_crash", .signs = signs },
            .outside => .{ .cause = .stopped, .signs = signs },
            .unknown => .{ .cause = .stopped, .kind = "unknown", .signs = signs },
        };
    }

    fn read(allocator: Allocator, path: []const u8, span: LogSpan, termination: ChildResult) !ChildEnd {
        return of(termination, if (termination.passed()) .{} else try readSigns(allocator, path, span));
    }

    /// Why a run that was stopped has no verdict.
    fn why(self: ChildEnd, allocator: Allocator) []const u8 {
        if (self.interrupted) return interrupted_reason;
        if (self.signs.held) |used| return time_limit.why(allocator, used) catch stopped_reason;
        if (self.signs.memory) |used| return memory_limit.why(allocator, used) catch stopped_reason;
        if (self.signs.memory_start) |used| return memory_limit.whyStart(allocator, used) catch stopped_reason;
        if (self.signs.engine_memory) return "libFuzzer stopped the run at its own memory limit, which counts the whole process, so no input is known to be at fault";
        if (self.timed_out) return "the run did not end in time, and how much processor time it used is not known, so it is not known to be slow";
        return if (self.kind != null) unknown_reason else stopped_reason;
    }

    /// The word for a failed run in `ExampleReport.outcome`.
    fn outcome(self: ChildEnd, termination: ChildResult) []const u8 {
        return switch (self.cause) {
            .stopped => "stopped",
            .host => "error",
            else => if (commandIs(self.kind orelse "", "timeout")) "timeout" else if (termination.signal != null) "crash" else "failed",
        };
    }

    /// The kind of finding this is, if it is one.
    fn finding(self: ChildEnd) ?[]const u8 {
        return if (self.cause == .failed) self.kind else null;
    }
};

const unknown_reason = "the process that ran it ended without a verdict and did not say why, so it proves nothing";
const stopped_reason = "something outside stopped the run before it ended, so it proves nothing; if nobody did, the system may have run out of memory";

fn classifyFinding(allocator: Allocator, path: []const u8, span: LogSpan, termination: ChildResult) !?[]const u8 {
    return (try ChildEnd.read(allocator, path, span, termination)).kind;
}

test "only a line of the host or of libFuzzer names a failure" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "[roc crashed] a message about an out-of-memory error, rss_limit and a timeout after 3 s", "roc_crash" },
        .{ "[roc dbg] [roc expect failed] ERROR: libFuzzer: timeout", null },
        .{ "  [roc-star leak] printed by the program", null },
        .{ "ERROR: libFuzzer: timeout after 1 seconds", null },
        .{ "==x== ERROR: libFuzzer: timeout after 1 seconds", null },
        .{ "==12== ERROR: libFuzzer: timeout after 1 seconds", null },
        .{ time_limit.mark ++ "used 1020 ms of processor time, over the limit of 1000 ms", "timeout" },
        .{ memory_limit.mark ++ "one input held 65 MiB, over the limit of 64 MiB", "oom" },
        .{ "==12== ERROR: libFuzzer: deadly signal", "native_crash" },
        .{ "[roc-star out of memory] 9 bytes", "oom" },
        .{ "[roc crashed] out of memory", "roc_crash" },
    };
    for (cases) |case| {
        var signs: LogSigns = .{};
        signs.read(case[0]);
        try std.testing.expectEqualStrings(case[1] orelse "", signs.kind orelse "");
    }
    // A Roc crash that libFuzzer also reports is still a Roc crash.
    var signs: LogSigns = .{};
    signs.read("[roc crashed] boom");
    signs.read("==12== ERROR: libFuzzer: deadly signal");
    try std.testing.expectEqualStrings("roc_crash", signs.kind.?);
    signs.read("#12\tINITED cov: 3 ft: 4 corp: 1/1b");
    try std.testing.expect(signs.corpus_read and !signs.interrupted);
    signs.read("==12== libFuzzer: run interrupted; exiting");
    try std.testing.expect(signs.interrupted);
}

test "a child that something else stopped is no finding" {
    const crash: ChildResult = if (native.windows) .{ .signal = 0xC000_0005 } else .{ .signal = @backingInt(std.c.SIG.SEGV) };
    const abort: ChildResult = if (native.windows) .{ .exit_code = 3 } else .{ .signal = @backingInt(std.c.SIG.ABRT) };
    for ([_]ChildResult{ crash, abort }) |ended| try std.testing.expectEqual(.failed, ChildEnd.of(ended, .{}).cause);
    const outside: []const ChildResult = if (native.windows)
        &.{ .{ .exit_code = 1 }, .{ .signal = 0xFFFF_FFFF }, .{ .signal = 0xC000_013A } }
    else
        &.{ .{ .signal = @backingInt(std.c.SIG.KILL) }, .{ .signal = @backingInt(std.c.SIG.TERM) }, .{ .signal = @backingInt(std.c.SIG.HUP) } };
    for (outside) |ended| {
        const end = ChildEnd.of(ended, .{});
        try std.testing.expectEqual(.stopped, end.cause);
        try std.testing.expectEqual(null, end.finding());
        try std.testing.expectEqualStrings("stopped", end.outcome(ended));
        // What the program did before it was stopped still counts.
        try std.testing.expectEqualStrings("leak", ChildEnd.of(ended, .{ .kind = "leak" }).finding().?);
    }
    // Nor one that ended after the user asked it to, unless it had failed.
    markInterrupted();
    defer stop_asked = false;
    try std.testing.expectEqualStrings(interrupted_reason, ChildEnd.of(abort, .{}).why(std.testing.failing_allocator));
    try std.testing.expectEqualStrings("leak", ChildEnd.of(abort, .{ .kind = "leak" }).finding().?);
    try std.testing.expectEqual(@as(u8, 130), outcomeExit("inconclusive"));
    try std.testing.expectEqual(@as(u8, 1), outcomeExit("finding"));
    stop_asked = false;
    // Neither is one that was given up before it had used its time, whatever
    // libFuzzer says while it writes the input down.
    for ([_][]const u8{ time_limit.held_mark ++ "after 10000 ms, 3 ms of processor time", "==1== ERROR: libFuzzer: timeout after 10 seconds", memory_limit.unclear_mark ++ "process 90 MiB, input 3 MiB, limit 60 MiB", memory_limit.start_mark ++ "process 35 MiB, limit 8 MiB", "==1== ERROR: libFuzzer: out-of-memory (used: 65Mb; limit: 64Mb)" }) |line| {
        var signs: LogSigns = .{};
        signs.read(line);
        signs.read("==1== ERROR: libFuzzer: deadly signal");
        const end = ChildEnd.of(abort, signs);
        try std.testing.expectEqual(.stopped, end.cause);
        try std.testing.expect(!std.mem.eql(u8, end.why(std.testing.failing_allocator), ""));
    }
    try std.testing.expectEqual(.stopped, ChildEnd.of(.{ .timed_out = true }, .{}).cause);
    try std.testing.expectEqualStrings("roc_crash", ChildEnd.of(.{ .timed_out = true }, .{ .kind = "roc_crash" }).finding().?);
    try std.testing.expectEqual(.stopped, ChildEnd.of(.{ .exit_code = 72 }, .{ .interrupted = true }).cause);
    try std.testing.expectEqual(.host, ChildEnd.of(.{ .exit_code = 2 }, .{}).cause);
    // Nor is one that ended with a status that nothing explains, unless it is
    // libFuzzer's own status for a failure.
    try std.testing.expectEqual(null, ChildEnd.of(.{ .exit_code = 71 }, .{}).finding());
    try std.testing.expectEqualStrings("unknown", ChildEnd.of(.{ .exit_code = 77 }, .{}).finding().?);
    try std.testing.expectEqual(null, ChildEnd.of(.{ .exit_code = 2 }, .{}).finding());
}

const monotonicMilliseconds = native.nowMs;

var target_argument: ?[]const u8 = null;
var performance_arguments: []const []const u8 = &.{};
var require_budget_exceeded = false;
/// The executable as the user named it, for the commands an agent report
/// prints, and whether a suite needs `--target=NAME` to select this member.
var display_executable: []const u8 = "TARGET";
var selector_needed = false;

pub fn setDisplayExecutable(name: []const u8) void {
    display_executable = name;
}

pub fn setSelectorNeeded(needed: bool) void {
    selector_needed = needed;
}

/// A command that took its input from a suite recording (recorded_commands.zig).
pub const FromRecording = struct {
    /// The arguments given, which repeat the command.
    invocation: []const []const u8,
    /// A finding's input before it was made smaller. `replay` runs it too.
    original: ?[]const u8 = null,
    /// Why a replay that passes is no evidence that the finding is fixed.
    doubt: ?[]const u8 = null,
};
var from_recording: ?FromRecording = null;

pub fn setFromRecording(source: FromRecording) void {
    from_recording = source;
}

/// Whether the target's input is a recording of a run (`Model.trace_target`).
/// Its declared recordings are then all that `check` and a suite run.
var recorded_input = false;
/// Whether the selected target has a property. A Bench workload has none.
var checks_apply = true;

pub fn setRecordedInput(recorded: bool) void {
    recorded_input = recorded;
}

/// What gives a target with no recorded input something to check.
const no_example = "This target declares no example and has no baseline; add an example to `examples`, or search for failures with `run`";
const no_recording = "This target declares no recording; add one to `examples`, or check a database with `validate`";

/// Whether this command ran no input, because none is recorded. That is no
/// evidence, and it is not reported as a pass.
fn checkedNothing(report: Report) bool {
    return report.examples.len == 0 and commandIs(report.command, "check") and commandIs(report.outcome, "passed");
}

const nothing_to_check = "nothing_to_check";

/// Beside a trace target there may be workloads, which have no property.
fn emptyOf(report: Report) verdicts.Empty {
    return if (recorded_input and report.nothing_to_check.len == 1) .recordings else .targets;
}

/// Turn `report` into that of a command that had nothing to check.
fn reportNothing(allocator: Allocator, report: *Report, targets: []const verdicts.Nothing) !void {
    report.outcome = nothing_to_check;
    report.nothing_to_check = targets;
    var said: std.ArrayList(u8) = .empty;
    for (targets, 0..) |one, i| {
        if (targets.len > 1) try said.print(allocator, "{s}{s}: ", .{ if (i == 0) "" else "; ", one.target });
        try said.appendSlice(allocator, one.reason);
    }
    report.error_message = said.items;
}

/// Why a campaign's inputs were no search, when libFuzzer could not see which
/// code they reached. Null when it could.
fn missingFeedback(health: *const Health) ?[]const u8 {
    if (@atomicLoad(u64, &health.attempted, .acquire) == 0 or health.coverage_read != 0) return null;
    return if (health.coverage_built == 0)
        "exploration ran without coverage feedback, so it only tried random inputs; build the target with `roc build --fuzz`"
    else
        "exploration ran without coverage feedback, so it only tried random inputs: libFuzzer did not read the coverage counters of this `--fuzz` build; this is a defect in roc-star, please report it";
}

/// Whether more than nine of ten inputs were rejected. The number that was kept
/// does not help: a generator that seldom makes a valid value makes the same few
/// again and again. QuickCheck gives up at about the same share.
fn mostRejected(attempted: u64, accepted: u64) bool {
    return attempted -| accepted > attempted / 10 * 9 + attempted % 10 * 9 / 10;
}

/// Why a campaign that kept something still tested too little to pass.
fn fewKept(allocator: Allocator, attempted: u64, accepted: u64) !?[]const u8 {
    if (accepted == 0 or !mostRejected(attempted, accepted)) return null;
    return try std.fmt.allocPrint(allocator, "only {d} of {d} inputs were kept, and the others were rejected, so too little was tested; change the generator to make values that the property accepts", .{ accepted, attempted });
}

test "a campaign that rejected more than nine of ten inputs tested too little" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2]u64{ .{ 0, 0 }, .{ 1, 1 }, .{ 10, 1 }, .{ 20_000, 20_000 }, .{ 20_000, 10_000 }, .{ 20_000, 2_000 }, .{ 100, 0 } }) |enough| try std.testing.expectEqual(null, try fewKept(a, enough[0], enough[1]));
    for ([_][2]u64{ .{ 11, 1 }, .{ 20_000, 1_999 }, .{ 3_791_588, 125_220 } }) |few| {
        const why = (try fewKept(a, few[0], few[1])).?;
        try std.testing.expect(std.mem.startsWith(u8, why, "only "));
        try std.testing.expectEqual(.inconclusive, judge(.{ .attempted = few[0], .accepted = few[1], .sparse = why }).outcome);
    }
}

test "only a campaign that was judged in full has passed" {
    const whole: Ending = .{ .attempted = 5, .accepted = 3 };
    try std.testing.expectEqual(Judgement{ .outcome = .passed }, judge(whole));
    const failed: ChildEnd = .{ .cause = .failed, .kind = "roc_crash" };
    const read: ChildEnd = .{ .cause = .stopped, .signs = .{ .corpus_read = true } };
    const Outcome = @FieldType(Judgement, "outcome");
    const cases = [_]struct { Ending, Outcome, []const u8, []const u8 }{
        // Nothing ran, or nothing was kept.
        .{ .{}, .inconclusive, "", "" },
        .{ .{ .attempted = 5 }, .inconclusive, "", "" },
        // It ran and was not guided, or a limit was not judged.
        .{ .{ .attempted = 5, .accepted = 3, .blind = "blind" }, .inconclusive, "blind", "" },
        .{ .{ .attempted = 5, .accepted = 3, .growth = "growth" }, .inconclusive, "growth", "" },
        .{ .{ .attempted = 50, .accepted = 3, .sparse = "few", .growth = "growth" }, .inconclusive, "few", "" },
        // Its own time limit ended it.
        .{ .{ .timed_out = true }, .inconclusive, "before the first input", "" },
        .{ .{ .timed_out = true, .attempted = 5, .accepted = 5 }, .inconclusive, "corpus was being read", "" },
        .{ .{ .timed_out = true, .end = read, .attempted = 5, .accepted = 5 }, .inconclusive, "was stopped", "" },
        .{ .{ .timed_out = true, .end = read, .attempted = 5, .accepted = 4, .why = "an input ran" }, .inconclusive, "an input ran", "" },
        // An input used up its time, or was given up before that.
        .{ .{ .end = .{ .cause = .failed, .kind = "timeout" }, .attempted = 5, .accepted = 4 }, .finding, "", "timeout" },
        .{ .{ .end = .{ .cause = .stopped }, .attempted = 5, .accepted = 4, .why = "held up" }, .inconclusive, "held up", "" },
        // Something else ended it, or the host could not go on.
        .{ .{ .end = .{ .cause = .stopped }, .attempted = 5, .accepted = 5 }, .inconclusive, "outside", "" },
        .{ .{ .end = .{ .cause = .host }, .attempted = 5, .accepted = 5 }, .infrastructure_error, "", "" },
        .{ .{ .end = .{ .cause = .failed, .kind = "unknown" } }, .infrastructure_error, "", "" },
        .{ .{ .end = .{ .cause = .stopped, .kind = "unknown" } }, .infrastructure_error, "", "" },
        .{ .{ .end = .{ .cause = .stopped, .kind = "unknown" }, .attempted = 5, .accepted = 5 }, .inconclusive, "outside", "" },
        // A finding stands, whatever else is missing.
        .{ .{ .end = failed, .attempted = 5, .accepted = 3, .blind = "blind", .sparse = "few", .growth = "growth" }, .finding, "", "roc_crash" },
        .{ .{ .end = failed }, .finding, "", "roc_crash" },
    };
    for (cases) |case| {
        const judged = judge(case[0]);
        try std.testing.expectEqual(case[1], judged.outcome);
        if (case[2].len == 0) try std.testing.expectEqual(null, judged.reason) else try std.testing.expect(std.mem.indexOf(u8, judged.reason.?, case[2]) != null);
        try std.testing.expectEqualStrings(case[3], judged.kind orelse "");
        try std.testing.expectEqual(@as(u8, if (judged.outcome == .infrastructure_error) 2 else 1), outcomeExit(@tagName(judged.outcome)));
        try std.testing.expect(!commandIs(judged.status(), "passed"));
    }
}

const growth_option = "--max-growth=";

/// The metrics this invocation set a growth limit on, separated by ", ".
fn growthLimits(allocator: Allocator) !?[]const u8 {
    var names: std.ArrayList(u8) = .empty;
    for (performance_arguments) |argument| {
        const value = valueAfter(argument, growth_option) orelse continue;
        try names.print(allocator, "{s}{s}", .{ if (names.items.len == 0) "" else ", ", value[0 .. std.mem.indexOfScalar(u8, value, ':') orelse value.len] });
    }
    return if (names.items.len == 0) null else names.items;
}

/// Why a growth limit this invocation set is not known to hold: only the end
/// of a worst-case search decides one, and not from every set of costs.
/// `health` is null for a command that ran no search.
fn unjudgedGrowth(allocator: Allocator, health: ?*const Health) !?[]const u8 {
    const asked = try growthLimits(allocator) orelse return null;
    const searched = health orelse return try std.fmt.allocPrint(allocator, "the growth limit on {s} was not judged: only a search for costly inputs can judge one, which needs `run` or `explore` and a `--fuzz` build", .{asked});
    if (@atomicLoad(u64, &searched.growth_reported, .acquire) == 0) return try std.fmt.allocPrint(allocator, "the growth limit on {s} was not judged: the search did not reach its end", .{asked});
    const length: usize = @intCast(@min(searched.growth_unjudged_length, searched.growth_unjudged.len));
    if (length == 0) return null;
    return try std.fmt.allocPrint(allocator, "the growth limit on {s} was not judged: the search found too few sizes of input, or costs that do not follow the size; search for longer, or allow larger inputs with `--max-input-size`", .{searched.growth_unjudged[0..length]});
}

/// How a campaign ended, as the supervisor saw it.
const Ending = struct {
    end: ChildEnd = .{ .cause = .passed },
    timed_out: bool = false,
    attempted: u64 = 0,
    accepted: u64 = 0,
    /// Why there is no verdict on the input that ran last, if it did not end.
    why: ?[]const u8 = null,
    /// See `missingFeedback`, `fewKept` and `unjudgedGrowth`.
    blind: ?[]const u8 = null,
    sparse: ?[]const u8 = null,
    growth: ?[]const u8 = null,
};

/// What a campaign proves. `reason` is null where the reader is told from the
/// finding's own messages, from the log or from the counts.
const Judgement = struct {
    outcome: enum { passed, inconclusive, finding, infrastructure_error },
    kind: ?[]const u8 = null,
    reason: ?[]const u8 = null,

    /// The word for `ExplorationReport.status`, which has none for an error.
    fn status(self: Judgement) []const u8 {
        return if (self.outcome == .infrastructure_error) "inconclusive" else @tagName(self.outcome);
    }
};

/// The verdict on a campaign. Whatever was not run, not judged or cut short
/// is never `passed`, and what ended the campaign from outside, its own time
/// limit included, is never a finding against the program. A finding stands
/// however it was found.
fn judge(ending: Ending) Judgement {
    if (ending.timed_out) {
        return .{ .outcome = .inconclusive, .reason = if (ending.why) |why|
            why
        else if (ending.attempted == 0)
            "the time ran out before the first input ran"
        else if (!ending.end.signs.corpus_read)
            "the time ran out while the saved corpus was being read, so no new input was tried; allow more with `--time`, or make the corpus smaller with `reduce-corpus`"
        else
            "the campaign did not end when its time was up, and was stopped" };
    }
    switch (ending.end.cause) {
        .passed => {},
        // libFuzzer leaves with a status of its own when it cannot start.
        .stopped => return if (ending.attempted == 0 and ending.end.kind != null)
            .{ .outcome = .infrastructure_error }
        else
            .{ .outcome = .inconclusive, .reason = ending.why orelse stopped_reason },
        .host => return .{ .outcome = .infrastructure_error },
        .failed => return if (ending.attempted == 0 and commandIs(ending.end.kind orelse "", "unknown"))
            .{ .outcome = .infrastructure_error }
        else
            .{ .outcome = .finding, .kind = ending.end.kind },
    }
    if (ending.blind) |why| return .{ .outcome = .inconclusive, .reason = why };
    if (ending.accepted == 0) return .{ .outcome = .inconclusive };
    if (ending.sparse) |why| return .{ .outcome = .inconclusive, .reason = why };
    if (ending.growth) |why| return .{ .outcome = .inconclusive, .reason = why };
    return .{ .outcome = .passed };
}

/// Budgets and worst-case search options (src/perf/search.zig), forwarded to
/// every supervised child like the target selector.
pub fn setPerformanceArguments(arguments: []const []const u8) void {
    performance_arguments = arguments;
}

/// When `minimize --keep-cost` derived a budget, require the minimized output
/// to fail specifically with `[roc-star budget exceeded]` before writing it.
pub fn setRequireBudgetExceeded(required: bool) void {
    require_budget_exceeded = required;
}

/// Borrow a stable selector to forward to each supervised invocation.
pub fn setTargetArgument(argument: []const u8) void {
    target_argument = argument;
}

extern "c" var environ: [*:null]const ?[*:0]const u8;

fn runChild(allocator: Allocator, argv: []const []const u8, log_path: []const u8, deadline_ms: ?u64) !ChildResult {
    return runChildObserved(allocator, argv, log_path, deadline_ms, null);
}

const CoverageProgress = struct {
    health: *Health,
    offset: u64,
    allocator: Allocator,
    tally: *const GoalTally,
    witnesses: []const u8,
    initial_corpus: []const [32]u8,
    required: bool,
    first_reported: [max_goals]bool = @splat(false),
    line: [4096]u8 = undefined,
    len: usize = 0,
    cov_edges: ?u64 = null,
    cov_features: ?u64 = null,
    prev_edges: ?u64 = null,
    prev_features: ?u64 = null,
    last_new_edge_ms: ?u64 = null,
    elapsed_ms: u64 = 0,
    corpus_units: ?u64 = null,
    corpus_bytes: ?u64 = null,
    exec_per_sec: ?u64 = null,
    peak_rss_mb: ?u64 = null,
    last_tick: ?u64 = null,
    tick_index: u64 = 0,

    fn emit(self: *CoverageProgress, fd: c_int, elapsed_ms: u64, final: bool) void {
        if (!final and self.last_tick != null and elapsed_ms - self.last_tick.? < 1000) return;
        self.last_tick = elapsed_ms;
        self.elapsed_ms = elapsed_ms;
        var chunk: [4096]u8 = undefined;
        // Read at most 64 KiB at each tick, leaving long logs for later ticks.
        for (0..16) |_| {
            const got = native.pread(fd, &chunk, chunk.len, @intCast(self.offset));
            if (got <= 0) break;
            self.offset += @intCast(got);
            for (chunk[0..@intCast(got)]) |byte| {
                if (byte == '\n') {
                    self.parse(self.line[0..self.len]);
                    self.len = 0;
                } else if (self.len < self.line.len) {
                    self.line[self.len] = byte;
                    self.len += 1;
                }
            }
        }
        const edges_grew = if (self.cov_edges) |edges| (self.prev_edges == null and edges > 0) or (self.prev_edges != null and edges > self.prev_edges.?) else false;
        const features_grew = if (self.cov_features) |ft| (self.prev_features == null and ft > 0) or (self.prev_features != null and ft > self.prev_features.?) else false;
        if (edges_grew or features_grew) self.last_new_edge_ms = elapsed_ms;
        if (self.cov_edges != null) self.prev_edges = self.cov_edges;
        if (self.cov_features != null) self.prev_features = self.cov_features;
        if (!suite_wire.active()) return;
        const rejected = @atomicLoad(u64, &self.health.rejected, .acquire);
        const decode_rejected = @min(rejected, @atomicLoad(u64, &self.health.decode_rejected, .acquire));
        var reached: u64 = 0;
        const goal_count = @min(max_goals, @atomicLoad(u64, &self.health.goal_count, .acquire));
        for (self.health.goals[0..@intCast(goal_count)], 0..) |*goal, i| {
            const inputs = @atomicLoad(u64, &goal.inputs, .acquire);
            if (inputs == 0) continue;
            reached += 1;
            if (i >= self.tally.goals.len or self.first_reported[i]) continue;
            self.first_reported[i] = true;
            const digest = std.fmt.bytesToHex(goal.first_sha256, .lower);
            // The frame names the witness only when it was sent.
            var sent = false;
            if (goal.witness_saved != 0) {
                const path = goalWitnessPath(self.allocator, self.witnesses, i) catch continue;
                sent = emitSuiteWitness(self.allocator, path, goal.first_sha256);
            }
            suite_wire.emit(.fuzz_goal, .{
                .name = self.tally.goals[i].name,
                .required = self.required,
                .reached = true,
                .inputs = inputs,
                .first = .{
                    .source = if (containsDigest(self.initial_corpus, goal.first_sha256)) "corpus" else "exploration",
                    .attempt = goal.first_attempt,
                    .elapsed_ms = elapsed_ms,
                    .input_sha256 = if (sent) @as(?[]const u8, &digest) else null,
                },
            });
        }
        suite_wire.emit(.fuzz_tick, .{
            .tick_idx = self.tick_index,
            .elapsed_ms = elapsed_ms,
            .attempted = @atomicLoad(u64, &self.health.attempted, .acquire),
            .accepted = @atomicLoad(u64, &self.health.accepted, .acquire),
            .decode_rejected = decode_rejected,
            .property_rejected = rejected - decode_rejected,
            .goals_reached = reached,
            .cov_edges = self.cov_edges,
            .cov_features = self.cov_features,
            .corpus_units = self.corpus_units,
            .corpus_bytes = self.corpus_bytes,
            .exec_per_sec = self.exec_per_sec,
            .peak_rss_mb = self.peak_rss_mb,
        });
        self.tick_index += 1;
    }

    fn parse(self: *CoverageProgress, line: []const u8) void {
        if (std.mem.startsWith(u8, line, "#")) {
            self.cov_edges = logNumber(line, " cov: ", "") orelse self.cov_edges;
            self.cov_features = logNumber(line, " ft: ", "") orelse self.cov_features;
            self.corpus_units = logNumber(line, " corp: ", "") orelse self.corpus_units;
            if (std.mem.indexOf(u8, line, " corp: ")) |at| {
                const rest = line[at + " corp: ".len ..];
                if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
                    self.corpus_bytes = logNumber(rest[slash..], "/", "size") orelse self.corpus_bytes;
                }
            }
            self.exec_per_sec = logNumber(line, " exec/s: ", "") orelse self.exec_per_sec;
            self.peak_rss_mb = logNumber(line, " rss: ", "") orelse self.peak_rss_mb;
        } else {
            self.exec_per_sec = logNumber(line, "stat::average_exec_per_sec:", "") orelse self.exec_per_sec;
            self.peak_rss_mb = logNumber(line, "stat::peak_rss_mb:", "") orelse self.peak_rss_mb;
        }
    }

    fn logNumber(line: []const u8, label: []const u8, format: []const u8) ?u64 {
        const at = std.mem.indexOf(u8, line, label) orelse return null;
        const text = std.mem.trimStart(u8, line[at + label.len ..], " \t");
        const end = std.mem.indexOfNone(u8, text, "0123456789") orelse text.len;
        const number = std.fmt.parseInt(u64, text[0..end], 10) catch return null;
        if (format.len == 0 or end == text.len) return number;
        return number *| switch (text[end]) {
            'K', 'k' => @as(u64, 1024),
            'M', 'm' => @as(u64, 1024 * 1024),
            'G', 'g' => @as(u64, 1024 * 1024 * 1024),
            else => @as(u64, 1),
        };
    }
};

fn childEnviron(allocator: Allocator, key: []const u8, value: []const u8) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(allocator);
    var i: usize = 0;
    const entries = if (native.windows) native.__p__environ().* else environ;
    while (entries[i]) |entry| : (i += 1) {
        const kv = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        if (eq == 0) continue;
        try map.put(kv[0..eq], kv[eq + 1 ..]);
    }
    try map.put(key, value);
    return map;
}

fn runChildObserved(allocator: Allocator, argv: []const []const u8, log_path: []const u8, deadline_ms: ?u64, progress: ?*CoverageProgress) !ChildResult {
    return runChildObservedEnv(allocator, argv, log_path, deadline_ms, progress, null);
}

/// The end of a child that was asked to stop and did not, or never started.
const interrupted_child: ChildResult = .{ .signal = if (native.windows) 0xC000_013A else @backingInt(std.c.SIG.INT) };

fn drainPipeToFile(pipe: std.Io.File, log: *std.c.FILE, drain_all: bool) void {
    var chunk: [65536]u8 = undefined;
    var rounds: usize = 0;
    while (drain_all or rounds < 64) : (rounds += 1) {
        const n = native.star_read_pipe(pipe.handle, &chunk, chunk.len);
        if (n <= 0) return;
        _ = std.c.fwrite(&chunk, 1, @intCast(n), log);
    }
}

fn runChildObservedEnv(allocator: Allocator, argv: []const []const u8, log_path: []const u8, deadline_ms: ?u64, progress: ?*CoverageProgress, environ_map: ?*const std.process.Environ.Map) !ChildResult {
    const log_z = try allocator.dupeSentinel(u8, log_path, 0);
    defer allocator.free(log_z);
    const log = native.fopen(log_z.ptr, "a+b") orelse return error.CannotCreateLog;
    defer _ = std.c.fclose(log);
    const output = native.file(fileno(log));
    var forwarded: std.ArrayList([]const u8) = .empty;
    defer forwarded.deinit(allocator);
    if (target_argument != null or performance_arguments.len != 0) {
        try forwarded.append(allocator, argv[0]);
        if (target_argument) |argument| try forwarded.append(allocator, argument);
        try forwarded.appendSlice(allocator, performance_arguments);
        try forwarded.appendSlice(allocator, argv[1..]);
    }
    const child_argv = if (forwarded.items.len != 0) forwarded.items else argv;
    const enclosed_by_suite = suite_wire.active();
    if (wasInterrupted()) return interrupted_child;
    try supervision.beginSupervising();
    const held = try job_child.spawn(io(), .{
        .argv = child_argv,
        .stdin = .ignore,
        .stdout = if (native.windows) .pipe else .{ .file = output },
        .stderr = if (native.windows) .pipe else .{ .file = output },
        .environ_map = environ_map,
        .pgid = if (native.windows or enclosed_by_suite) null else 0,
    }, &job_child.whole);
    var child = held.child;
    if (native.windows) {
        defer child.kill(io());
        defer _ = native.CloseHandle(held.job.?);
        const started = monotonicMilliseconds();
        var asked: ?u64 = null;
        while (true) {
            if (child.stdout) |p| drainPipeToFile(p, log, false);
            if (child.stderr) |p| drainPipeToFile(p, log, false);
            _ = native.fflush(log);
            const wait = native.WaitForSingleObject(child.id.?, 10);
            const elapsed = monotonicMilliseconds() - started;
            if (wait == 0) {
                if (child.stdout) |p| drainPipeToFile(p, log, true);
                if (child.stderr) |p| drainPipeToFile(p, log, true);
                _ = native.fflush(log);
            }
            if (progress) |p| p.emit(fileno(log), elapsed, wait == 0);
            switch (wait) {
                0 => {
                    var raw_code: u32 = 1;
                    const got_code = native.GetExitCodeProcess(child.id.?, &raw_code) != 0;
                    _ = try child.wait(io());
                    if (!got_code) return .{ .signal = 0 };
                    return if (raw_code <= 255) .{ .exit_code = @intCast(raw_code) } else .{ .signal = raw_code };
                },
                // Ctrl-C reaches every process of the console.
                258 => if (wasInterrupted()) {
                    if (asked == null) asked = elapsed;
                    if (elapsed - asked.? >= interrupt_grace_ms) return interrupted_child;
                } else if (deadline_ms) |deadline| {
                    if (elapsed >= deadline) return .{ .timed_out = true };
                },
                else => return error.CannotWaitForChild,
            }
        }
    }
    const process_group = child.id.?;
    defer {
        if (!enclosed_by_suite) _ = std.c.kill(-process_group, .KILL);
        child.kill(io());
    }
    const started = monotonicMilliseconds();
    var asked: ?u64 = null;
    while (true) {
        var status: c_int = 0;
        const pid = std.c.waitpid(child.id.?, &status, std.c.W.NOHANG);
        if (pid > 0) {
            // No pipes or progress handles were created. waitpid has reaped it.
            child.id = null;
            if (!enclosed_by_suite) try stopProcessGroup(process_group);
            if (progress) |p| p.emit(fileno(log), monotonicMilliseconds() - started, true);
            const bits: u32 = @bitCast(status);
            if (std.c.W.IFEXITED(bits)) return .{ .exit_code = std.c.W.EXITSTATUS(bits) };
            if (std.c.W.IFSIGNALED(bits)) return .{ .signal = @backingInt(std.c.W.TERMSIG(bits)) };
            return .{ .signal = 0 };
        }
        if (pid < 0) {
            if (std.posix.errno(pid) == .INTR) continue;
            return error.CannotWaitForChild;
        }
        if (progress) |p| p.emit(fileno(log), monotonicMilliseconds() - started, false);
        if (wasInterrupted() and asked == null) {
            // The child leads a group of its own, so Ctrl-C did not reach it.
            asked = monotonicMilliseconds();
            _ = std.c.kill(if (enclosed_by_suite) process_group else -process_group, .INT);
        }
        const refused = if (asked) |since| monotonicMilliseconds() - since >= interrupt_grace_ms else false;
        if (refused or (if (deadline_ms) |deadline| monotonicMilliseconds() - started >= deadline else false)) {
            if (!enclosed_by_suite) _ = std.c.kill(-process_group, .KILL);
            child.kill(io());
            if (!enclosed_by_suite) try stopProcessGroup(process_group);
            if (progress) |p| p.emit(fileno(log), monotonicMilliseconds() - started, true);
            return if (refused) interrupted_child else .{ .timed_out = true };
        }
        const pause = std.c.timespec{ .sec = 0, .nsec = 10_000_000 };
        _ = std.c.nanosleep(&pause, null);
    }
}

fn stopProcessGroup(process_group: std.c.pid_t) !void {
    _ = std.c.kill(-process_group, .KILL);
    const started = monotonicMilliseconds();
    while (true) {
        const alive = std.c.kill(-process_group, @fromBackingInt(@intCast(0)));
        if (alive != 0 and std.posix.errno(alive) == .SRCH) return;
        if (monotonicMilliseconds() - started >= 5000) return error.WorkerProcessGroupDidNotTerminate;
        const pause = std.c.timespec{ .sec = 0, .nsec = 10_000_000 };
        _ = std.c.nanosleep(&pause, null);
    }
}

/// What the examples prove together: a finding stands, and one that did not
/// run to its end, or that decided nothing, leaves the rest without a verdict.
fn examplesOutcome(examples: []const ExampleReport) []const u8 {
    var result: []const u8 = "passed";
    for (examples) |example| {
        if (commandIs(example.outcome, "passed")) continue;
        if (commandIs(example.outcome, "error")) {
            result = "infrastructure_error";
        } else if (commandIs(example.outcome, "stopped") or example.undecided != null) {
            if (commandIs(result, "passed")) result = "inconclusive";
        } else return "finding";
    }
    return result;
}

test "an example that did not run to its end is neither a pass nor a finding" {
    const cases = [_]struct { []const []const u8, []const u8, u8 }{
        .{ &.{ "passed", "passed" }, "passed", 0 },
        .{ &.{ "passed", "stopped" }, "inconclusive", 1 },
        .{ &.{ "stopped", "error", "passed" }, "infrastructure_error", 2 },
        .{ &.{ "error", "stopped" }, "infrastructure_error", 2 },
        .{ &.{ "passed", "undecided" }, "inconclusive", 1 },
        .{ &.{ "undecided", "error" }, "infrastructure_error", 2 },
        .{ &.{ "undecided", "rejected" }, "finding", 1 },
        .{ &.{ "stopped", "error", "crash" }, "finding", 1 },
        .{ &.{"rejected"}, "finding", 1 },
        .{ &.{"timeout"}, "finding", 1 },
        .{ &.{"incomplete_observations"}, "finding", 1 },
    };
    for (cases) |case| {
        var reports: [3]ExampleReport = undefined;
        for (case[0], reports[0..case[0].len]) |outcome, *one| one.* = .{ .name = "", .revision = "", .input_sha256 = "", .input_path = "", .outcome = outcome, .undecided = if (commandIs(outcome, "undecided")) "why" else null, .termination = .{} };
        const outcome = examplesOutcome(reports[0..case[0].len]);
        try std.testing.expectEqualStrings(case[1], outcome);
        try std.testing.expectEqual(case[2], outcomeExit(outcome));
    }
}

const ExampleReport = struct {
    name: []const u8,
    revision: []const u8,
    input_sha256: []const u8,
    input_path: []const u8,
    outcome: []const u8,
    duration_ms: ?u64 = null,
    breadcrumbs: ?std.json.Value = null,
    termination: ChildResult,
    finding_kind: ?[]const u8 = null,
    log: LogSpan = .{},
    // A missing worker result leaves these unknown. Fatal outcomes remain
    // separate from the partial evidence preserved in the original snapshot.
    metric_valid: ?bool = null,
    trace_rules_passed: ?bool = null,
    capture_complete: ?bool = null,
    observations: ?std.json.Value = null,
    diagnostics: ?std.json.Value = null,
    /// The declared goals this input reached, when it was kept.
    goals_reached: ?[]const []const u8 = null,
    /// Why a trace target decided nothing about this recording, when `outcome`
    /// is `undecided`.
    undecided: ?[]const u8 = null,
};

/// The first input that reached a goal: a declared example, an input of the
/// corpus exploration started from (which includes copies of the examples), or
/// one the search made. `replay`, `show` and `retain` take `input_path`; it is
/// null only when the bytes could not be saved.
const GoalWitness = struct {
    source: []const u8,
    example: ?[]const u8 = null,
    attempt: ?u64 = null,
    input_path: ?[]const u8 = null,
    input_sha256: []const u8,
    input_length: u64,
};
const GoalReport = struct {
    name: []const u8,
    reached: bool = false,
    /// Kept executions that reached it: each passing example, and each kept
    /// exploration execution, the corpus replayed at its start included.
    inputs: u64 = 0,
    first: ?GoalWitness = null,
};
const GoalsReport = struct {
    status: []const u8 = "not_graded",
    required: bool = false,
    declared: u64 = 0,
    reached: u64 = 0,
    unreached: []const []const u8 = &.{},
    inventory: []const GoalReport = &.{},
};

/// The campaign's goal tally. Examples are counted first, in declaration
/// order, then exploration, so a goal's witness is the earliest input of the
/// campaign that reached it.
const GoalTally = struct {
    goals: []GoalReport,

    fn init(allocator: Allocator, names: []const []const u8) !GoalTally {
        const goals = try allocator.alloc(GoalReport, names.len);
        for (goals, names) |*goal, name| goal.* = .{ .name = name };
        return .{ .goals = goals };
    }

    fn count(self: GoalTally, name: []const u8, witness: GoalWitness, inputs: u64) void {
        for (self.goals) |*goal| {
            if (!std.mem.eql(u8, goal.name, name)) continue;
            goal.reached = true;
            goal.inputs += inputs;
            if (goal.first == null) goal.first = witness;
            return;
        }
    }

    fn example(self: GoalTally, result: ExampleReport, length: u64) void {
        if (!commandIs(result.outcome, "passed")) return;
        for (result.goals_reached orelse return) |name| {
            self.count(name, .{ .source = "example", .example = result.name, .input_path = result.input_path, .input_sha256 = result.input_sha256, .input_length = length }, 1);
        }
    }

    fn report(self: GoalTally, allocator: Allocator, required: bool) !GoalsReport {
        var unreached: std.ArrayList([]const u8) = .empty;
        for (self.goals) |goal| if (!goal.reached) try unreached.append(allocator, goal.name);
        return .{
            .status = if (self.goals.len == 0) "none_declared" else if (unreached.items.len == 0) "reached" else "unreached",
            .required = required,
            .declared = self.goals.len,
            .reached = self.goals.len - unreached.items.len,
            .unreached = try unreached.toOwnedSlice(allocator),
            .inventory = try allocator.dupe(GoalReport, self.goals),
        };
    }
};
const ExplorationReport = struct {
    status: []const u8 = "not_requested",
    skipped_reason: ?[]const u8 = null,
    /// How many of the program's coverage counters guided the search. A
    /// campaign that ran with 0 is never `passed`.
    coverage_counters: u64 = 0,
    attempted: u64 = 0,
    accepted: u64 = 0,
    rejected: u64 = 0,
    termination: ?ChildResult = null,
    finding_kind: ?[]const u8 = null,
    log: ?LogSpan = null,
    original_input: ?[]const u8 = null,
    original_input_length: ?u64 = null,
    original_input_sha256: ?[]const u8 = null,
    original_input_complete: bool = false,
    original_trace: ?[]const u8 = null,
    original_trace_input_matches: bool = false,
    breadcrumbs: ?[]const u8 = null,
    breadcrumb_complete: bool = true,
    /// `worst/summary.json` of a worst-case search (`--maximize`).
    worst_case_summary: ?[]const u8 = null,
};
const Report = struct {
    format: []const u8 = report_format,
    metric_version: []const u8 = metric_version,
    target: []const u8,
    host_target: []const u8,
    profile: []const u8,
    command: []const u8,
    outcome: []const u8 = "passed",
    baseline_status: []const u8 = "not_checked",
    baseline_path: []const u8,
    baseline_comparison: Comparison = .{},
    examples: []const ExampleReport = &.{},
    exploration: ExplorationReport = .{},
    error_message: ?[]const u8 = null,
    provenance: Provenance = .{},
    preparation: PreparationReport = .{},
    configuration: Configuration = .{},
    goals: GoalsReport = .{},
    /// The selected targets that had nothing to check.
    nothing_to_check: []const verdicts.Nothing = &.{},
    /// What the target cannot try, however long it runs.
    limits: []const []const u8 = &.{},
};

const ShownMismatch = struct {
    example: []const u8 = "",
    expected_sha256: []const u8,
    actual_sha256: []const u8,
    shown_text: ?[]const u8 = null,
    show_failed: bool = false,
};

const ExampleDiagnostics = struct {
    reject_reason: RejectReason = .none,
    shown_mismatch: ?ShownMismatch = null,
    walk_snapshot: ?ModelSnapshot = null,
    raw_breadcrumbs: ?[]const u8 = null,
    walk_events_listed: u64 = 0,
};

const ExplorationDiagnostics = struct {
    decode_rejected: u64 = 0,
    property_rejected: u64 = 0,
    model_mode: u64 = 0,
    model_outside: u64 = 0,
    model_outside_rules: [64]u64 = @splat(0),
    last_new_edge_ms: ?u64 = null,
    elapsed_ms: u64 = 0,
    unmatched_marks: []const []const u8 = &.{},
    walk_snapshot: ?ModelSnapshot = null,
    raw_breadcrumbs: ?[]const u8 = null,
    /// Set when the campaign ran blind (see `missingFeedback`).
    missing_feedback: ?[]const u8 = null,
    /// Why the campaign is inconclusive (see `judge`).
    reason: ?[]const u8 = null,
    /// The campaign could not run, which `ExplorationReport.status` cannot say.
    host_failed: bool = false,
    walk_events_listed: u64 = 0,
};

const ReportDiagnostics = struct {
    examples: []const ExampleDiagnostics = &.{},
    exploration: ExplorationDiagnostics = .{},
    failure: ?Failure = null,
};

/// Why a campaign did not pass, for the console, `summary.md` and stdout.
const Failure = struct {
    /// One plain sentence.
    reason: []const u8,
    /// The failure lines of the log, as they were printed.
    messages: []const []const u8 = &.{},
    input_path: ?[]const u8 = null,
    /// The target's `show` of the input.
    shown: ?[]const u8 = null,
    /// Commands to run next, each with what it is for.
    next: []const [2][]const u8 = &.{},
    /// Whether the report lists it in a section of its own already.
    listed: bool = false,
};

fn levenshtein(a: []const u8, b: []const u8) usize {
    if (a.len == 0) return b.len;
    if (b.len == 0) return a.len;
    if (a.len > max_goal_name_bytes or b.len > max_goal_name_bytes) return @max(a.len, b.len);
    var row: [max_goal_name_bytes + 1]usize = undefined;
    for (0..b.len + 1) |j| row[j] = j;
    for (a, 0..) |ac, i| {
        var prev_diag = row[0];
        row[0] = i + 1;
        for (b, 0..) |bc, j| {
            const old = row[j + 1];
            const cost: usize = if (std.ascii.toLower(ac) == std.ascii.toLower(bc)) 0 else 1;
            row[j + 1] = @min(@min(row[j + 1] + 1, row[j] + 1), prev_diag + cost);
            prev_diag = old;
        }
    }
    return row[b.len];
}

const TypoSuggestion = struct { candidate: []const u8, distance: usize };

fn suggestGoalTypo(goal: []const u8, candidates: []const []const u8) ?TypoSuggestion {
    if (goal.len == 0 or candidates.len == 0) return null;
    const max_dist: usize = @min(3, @max(@as(usize, 1), goal.len / 3 + 1));
    var best: ?TypoSuggestion = null;
    for (candidates) |candidate| {
        if (candidate.len == 0 or std.mem.eql(u8, goal, candidate)) continue;
        const d = levenshtein(goal, candidate);
        if (d <= max_dist and d < goal.len) {
            if (best == null or d < best.?.distance) best = .{ .candidate = candidate, .distance = d };
        }
    }
    return best;
}

fn appendUniqueCandidate(allocator: Allocator, list: *std.ArrayList([]const u8), name: []const u8) void {
    if (name.len == 0 or std.mem.eql(u8, name, "$property")) return;
    for (list.items) |existing| if (std.mem.eql(u8, existing, name)) return;
    list.append(allocator, name) catch {};
}

fn collectCandidatesFromTraceValue(allocator: Allocator, value: std.json.Value, list: *std.ArrayList([]const u8)) void {
    if (value != .object) return;
    if (value.object.get("events")) |events| if (events == .array) {
        for (events.array.items) |ev| if (ev == .object) {
            if (ev.object.get("name")) |n| if (n == .string) appendUniqueCandidate(allocator, list, n.string);
        };
    };
    if (value.object.get("regions")) |regions| if (regions == .array) {
        for (regions.array.items) |reg| if (reg == .object) {
            if (reg.object.get("name")) |n| if (n == .string) appendUniqueCandidate(allocator, list, n.string);
        };
    };
}

fn collectGoalCandidates(allocator: Allocator, report: Report, diag: ReportDiagnostics) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (diag.exploration.unmatched_marks) |mark| appendUniqueCandidate(allocator, &list, mark);
    for (report.examples) |ex| {
        if (ex.observations) |obs| if (obs == .array) {
            for (obs.array.items) |reg| if (reg == .object) {
                if (reg.object.get("name")) |n| if (n == .string) appendUniqueCandidate(allocator, &list, n.string);
            };
        };
        if (ex.diagnostics) |d| collectCandidatesFromTraceValue(allocator, d, &list);
    }
    if (report.exploration.original_trace) |trace_path| {
        if (readFile(allocator, trace_path, max_json_len)) |bytes| {
            if (std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always })) |val| {
                collectCandidatesFromTraceValue(allocator, val, &list);
            } else |_| {}
        } else |_| {}
    }
    return list.items;
}

fn checkShownDrift(allocator: Allocator, executable: []const u8, example: Example, input_path: []const u8, report_dir: []const u8, index: usize, log_path: []const u8, timeout_ms: u64) ?ShownMismatch {
    if (example.shown_sha256.len == 0) return null;
    const shown_path = std.fmt.allocPrint(allocator, "{s}/example-{d}-shown.txt", .{ report_dir, index }) catch return null;
    const argv = [_][]const u8{ executable, "__quality-worker", input_path, shown_path, "show" };
    const result = runChild(allocator, &argv, log_path, inputDeadline(timeout_ms)) catch {
        return .{ .example = example.name, .expected_sha256 = example.shown_sha256, .actual_sha256 = "", .show_failed = true };
    };
    if (!result.passed()) {
        if (wasInterrupted()) return null;
        return .{ .example = example.name, .expected_sha256 = example.shown_sha256, .actual_sha256 = "", .show_failed = true };
    }
    const shown = readFile(allocator, shown_path, max_json_len) catch {
        return .{ .example = example.name, .expected_sha256 = example.shown_sha256, .actual_sha256 = "", .show_failed = true };
    };
    const actual_sha = hash(allocator, shown) catch return null;
    if (std.ascii.eqlIgnoreCase(actual_sha, example.shown_sha256)) return null;
    return .{
        .example = example.name,
        .expected_sha256 = example.shown_sha256,
        .actual_sha256 = actual_sha,
        .shown_text = shown,
    };
}

fn runWalkDiagnosticReplay(allocator: Allocator, executable: []const u8, input_path: []const u8, report_dir: []const u8, prefix: []const u8, timeout_ms: u64) ?ModelSnapshot {
    const shared_path = std.fmt.allocPrint(allocator, "{s}/{s}-walk-diag.shared", .{ report_dir, prefix }) catch return null;
    const result_path = std.fmt.allocPrint(allocator, "{s}/{s}-walk-diag.json", .{ report_dir, prefix }) catch return null;
    const log_path = std.fmt.allocPrint(allocator, "{s}/{s}-walk-diag.log", .{ report_dir, prefix }) catch return null;
    const mapping = mapHealth(allocator, shared_path, .ordinary) catch return null;
    defer mapping.unmap();
    var env = childEnviron(allocator, "ROC_STAR_WALK_DIAGNOSTIC", "1") catch return null;
    defer env.deinit();
    const argv = [_][]const u8{ executable, "__quality-worker", input_path, result_path, "run", "normal", "no-leaks", "0", shared_path };
    _ = runChildObservedEnv(allocator, &argv, log_path, timeout_ms, null, &env) catch return null;
    const health = mapping.health;
    if (health.breadcrumb_length == 0 or health.breadcrumb_sequence % 2 != 0) return null;
    const count: usize = @intCast(@min(health.breadcrumb_length, health.breadcrumb.len));
    const snap = parseModelSnapshot(health.breadcrumb[0..count]) orelse return null;
    return .{
        .phase = snap.phase,
        .depth = snap.depth,
        .state = allocator.dupe(u8, snap.state) catch return null,
        .event = allocator.dupe(u8, snap.event) catch return null,
        .trace = allocator.dupe(u8, snap.trace) catch return null,
    };
}

const Configuration = struct {
    invocation_deadline_ms: u64 = 10_000,
    campaign_deadline_ms: ?u64 = null,
    leak_detection: bool = true,
    detailed_capture: bool = false,
    corpus: ?[]const u8 = null,
    /// A goal that no input reached did not fail the run.
    allow_unreached_goals: bool = false,
    exploration_options: []const []const u8 = &.{},
    /// Budgets and worst-case search options (src/perf/search.zig), as given.
    performance_options: []const []const u8 = &.{},
};

/// The performance options every process of this campaign inherited.
fn performanceOptions(allocator: Allocator) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (performance_arguments) |option| if (!std.mem.startsWith(u8, option, "--progress-fd=")) try list.append(allocator, option);
    return list.toOwnedSlice(allocator);
}

/// Where a worst-case search left its summary, when this campaign ran one.
fn worstCaseSummary(allocator: Allocator, options: []const []const u8) !?[]const u8 {
    var searching = false;
    var directory: []const u8 = ".roc-star/worst";
    for (options) |option| {
        if (std.mem.startsWith(u8, option, "--maximize=") or std.mem.startsWith(u8, option, "--max-growth=")) searching = true;
        if (valueAfter(option, "--worst-dir=")) |value| directory = value;
    }
    if (!searching and !suite_wire.active()) return null;
    const path = try std.fs.path.join(allocator, &.{ directory, "summary.json" });
    _ = std.Io.Dir.cwd().statFile(io(), path, .{}) catch return null;
    return path;
}

const PreparationReport = struct {
    status: []const u8 = "not_requested",
    termination: ?ChildResult = null,
    finding_kind: ?[]const u8 = null,
    log: ?LogSpan = null,
    error_message: ?[]const u8 = null,
};
const PreparedInventory = struct { examples: []const Example = &.{}, goals: []const []const u8 = &.{}, evidence: PreparationReport };

const Provenance = struct {
    source_revision: ?[]const u8 = null,
    roc_version: ?[]const u8 = null,
    platform_release: ?[]const u8 = null,
    platform_sha256: ?[]const u8 = null,
};

pub const default_memory_limit = 2048;

/// Why this option cannot be used, or null. libFuzzer reads its numbers into
/// 32 bits and cuts off what does not fit, or stops at the first letter, so a
/// typing error would change a campaign without a word.
pub fn optionProblem(allocator: Allocator, arg: []const u8) !?[]const u8 {
    const Number = struct { []const u8, u64, u64, []const u8 };
    const most = std.math.maxInt(i32);
    for ([_]Number{
        .{ "--memory-limit=", 0, most, "MiB, or 0 for no limit" },
        .{ "--seed=", 0, std.math.maxInt(u32), "" },
        .{ "--runs=", 0, most, "inputs" },
        .{ "--time=", 0, most, "seconds" },
        .{ "--timeout=", 1, most, "seconds" },
        .{ "--max-input-size=", 1, max_input_len, "bytes" },
    }) |number| {
        const text = valueAfter(arg, number[0]) orelse continue;
        const value = std.fmt.parseUnsigned(u64, text, 10) catch null;
        if (value) |n| if (n >= number[1] and n <= number[2] and std.mem.indexOfScalar(u8, text, '_') == null) return null;
        return try std.fmt.allocPrint(allocator, "{s} needs a whole number from {d} to {d}{s}{s}, not `{s}`", .{ number[0][0 .. number[0].len - 1], number[1], number[2], if (number[3].len == 0) "" else " ", number[3], text });
    }
    const path = valueAfter(arg, "--dictionary=") orelse return null;
    if (path.len == 0) return "--dictionary needs a file";
    const text = readFile(allocator, path, max_json_len) catch return try std.fmt.allocPrint(allocator, "cannot read the dictionary {s}", .{path});
    return dictionaryProblem(allocator, path, text);
}

/// The rules of libFuzzer, which gives up on a dictionary it cannot read.
fn dictionaryProblem(allocator: Allocator, path: []const u8, text: []const u8) !?[]const u8 {
    const space = " \t\r\n\x0b\x0c";
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    var entries: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, space);
        if (line.len == 0 or line[0] == '#') continue;
        if (!dictionaryEntry(line)) return try std.fmt.allocPrint(allocator, "line {d} of the dictionary {s} is not an entry: write it as \"text\" or name=\"text\", with \\\\, \\\" and \\xAB for other bytes", .{ number, path });
        entries += 1;
    }
    return if (entries == 0) try std.fmt.allocPrint(allocator, "the dictionary {s} has no entries", .{path}) else null;
}

fn dictionaryEntry(line: []const u8) bool {
    const open = std.mem.indexOfScalar(u8, line, '"') orelse return false;
    if (line.len < open + 3 or line[line.len - 1] != '"') return false;
    const token = line[open + 1 .. line.len - 1];
    var at: usize = 0;
    while (at < token.len) : (at += 1) {
        if (!std.ascii.isPrint(token[at]) and !std.ascii.isWhitespace(token[at])) return false;
        if (token[at] != '\\') continue;
        const rest = token[at + 1 ..];
        if (rest.len >= 1 and (rest[0] == '\\' or rest[0] == '"')) {
            at += 1;
        } else if (rest.len >= 3 and rest[0] == 'x' and std.ascii.isHex(rest[1]) and std.ascii.isHex(rest[2])) {
            at += 3;
        } else return false;
    }
    return true;
}

test "an option that libFuzzer would misread is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "--memory-limit=0", "--memory-limit=2048", "--seed=4294967295", "--runs=0", "--time=0", "--timeout=1", "--max-input-size=1", "--detailed", "" }) |good| try std.testing.expectEqual(@as(?[]const u8, null), try optionProblem(arena, good));
    for ([_][]const u8{ "--memory-limit=2g", "--memory-limit=", "--memory-limit=-1", "--memory-limit=4294967296", "--seed=4294967296", "--seed=abc", "--runs=2147483648", "--runs=1_000", "--time=1.5", "--timeout=0", "--timeout=99999999999999999999", "--max-input-size=0", "--dictionary=", "--dictionary=no/such/file" }) |bad| try std.testing.expect((try optionProblem(arena, bad)) != null);
    for ([_][]const u8{ "\"a\"", "# a comment\n\n  name=\"a\\x0A\\\\\\\"\"  \r\n", "\"a b\"\n" }) |good| try std.testing.expectEqual(@as(?[]const u8, null), try dictionaryProblem(arena, "d", good));
    for ([_][]const u8{ "", "# nothing\n", "word", "\"\"", "\"a", "\"a\\n\"", "\"a\\x0\"", "\"good\"\nbad\n" }) |bad| try std.testing.expect((try dictionaryProblem(arena, "d", bad)) != null);
}

/// Why `command` cannot obey this option, which it would otherwise ignore.
fn optionElsewhere(command: []const u8, arg: []const u8) ?[]const u8 {
    const searching = commandIs(command, "run") or commandIs(command, "explore");
    if (!searching and std.mem.startsWith(u8, arg, "--seed=")) return "--seed applies only to run and explore, which make inputs up";
    if (!searching and std.mem.startsWith(u8, arg, "--dictionary=")) return "--dictionary applies only to run and explore, which make inputs up";
    if (std.mem.startsWith(u8, arg, "--memory-limit=")) {
        for ([_][]const u8{ "run", "explore", "check", "accept", "replay", "measure" }) |known| if (commandIs(command, known)) return null;
        return "--memory-limit applies only to run, explore, check, accept, replay and measure";
    }
    return null;
}

const Options = struct {
    command: []const u8,
    arguments: []const []const u8 = &.{},
    report_dir: ?[]const u8 = null,
    baseline: ?[]const u8 = null,
    profile: []const u8 = "default",
    timeout_ms: u64 = 10_000,
    detailed: bool = false,
    no_detect_leaks: bool = false,
    allow_unreached_goals: bool = false,
    allow_increase: bool = false,
    suite_shrink: bool = false,
    require_budget_exceeded: bool = false,
    corpus: []const u8 = ".roc-star/corpus",
    exploration_options: []const []const u8 = &.{},
    campaign_deadline_ms: ?u64 = 75_000,
    /// In MiB. A campaign has a limit of `default_memory_limit` without one.
    memory_limit: ?u64 = null,
    time_seconds: ?u64 = null,
    provenance: Provenance = .{},
};

fn valueAfter(arg: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, arg, prefix)) arg[prefix.len..] else null;
}

fn parseOptions(allocator: Allocator, argc: usize, argv: [*][*:0]u8) !Options {
    var options = Options{ .command = if (argc < 2 or std.mem.startsWith(u8, std.mem.span(argv[1]), "--")) "run" else std.mem.span(argv[1]) };
    var next: usize = if (argc < 2 or std.mem.startsWith(u8, std.mem.span(argv[1]), "--")) 1 else 2;
    var positional: std.ArrayList([]const u8) = .empty;
    var exploration_args: std.ArrayList([]const u8) = .empty;
    var time: ?u64 = null;
    var has_runs = false;
    while (next < argc) : (next += 1) {
        const arg = std.mem.span(argv[next]);
        if (suite_wire.active() and commandIs(arg, "--suite-shrink")) {
            options.suite_shrink = true;
            continue;
        }
        if (optionElsewhere(options.command, arg) orelse try optionProblem(allocator, arg)) |why| fail(why);
        if (valueAfter(arg, "--report-dir=")) |v| {
            if (options.report_dir != null or v.len == 0) return error.InvalidReportDirectory;
            options.report_dir = v;
        } else if (valueAfter(arg, "--baseline=")) |v| {
            if (options.baseline != null or v.len == 0) return error.InvalidBaselinePath;
            options.baseline = v;
        } else if (valueAfter(arg, "--profile=")) |v| {
            if (v.len == 0) return error.InvalidProfile;
            options.profile = v;
        } else if (valueAfter(arg, "--timeout=")) |v| {
            const seconds = try std.fmt.parseUnsigned(u64, v, 10);
            if (seconds == 0) return error.InvalidInvocationDeadline;
            options.timeout_ms = try std.math.mul(u64, seconds, 1000);
            try exploration_args.append(allocator, arg);
        } else if (valueAfter(arg, "--time=")) |v| {
            time = try std.fmt.parseUnsigned(u64, v, 10);
            try exploration_args.append(allocator, arg);
        } else if (valueAfter(arg, "--runs=")) |v| {
            _ = try std.fmt.parseUnsigned(u64, v, 10);
            has_runs = true;
            try exploration_args.append(allocator, arg);
        } else if (std.mem.eql(u8, arg, "--detailed")) {
            options.detailed = true;
        } else if (std.mem.eql(u8, arg, "--no-detect-leaks")) {
            options.no_detect_leaks = true;
            try exploration_args.append(allocator, arg);
        } else if (std.mem.eql(u8, arg, "--allow-unreached-goals")) {
            options.allow_unreached_goals = true;
        } else if (std.mem.eql(u8, arg, "--allow-increase")) {
            options.allow_increase = true;
        } else if (valueAfter(arg, "--max-input-size=")) |value| {
            const length = try std.fmt.parseUnsigned(usize, value, 10);
            if (length == 0 or length > max_input_len) return error.InvalidMaximumInputSize;
            try exploration_args.append(allocator, arg);
        } else if (valueAfter(arg, "--source-revision=")) |v| {
            if (v.len == 0 or options.provenance.source_revision != null) return error.InvalidProvenance;
            options.provenance.source_revision = v;
        } else if (valueAfter(arg, "--roc-version=")) |v| {
            if (v.len == 0 or options.provenance.roc_version != null) return error.InvalidProvenance;
            options.provenance.roc_version = v;
        } else if (valueAfter(arg, "--platform-release=")) |v| {
            if (v.len == 0 or options.provenance.platform_release != null) return error.InvalidProvenance;
            options.provenance.platform_release = v;
        } else if (valueAfter(arg, "--platform-sha256=")) |v| {
            if (v.len != 64 or options.provenance.platform_sha256 != null) return error.InvalidProvenance;
            for (v) |byte| if (!std.ascii.isHex(byte)) return error.InvalidProvenance;
            options.provenance.platform_sha256 = v;
        } else if (valueAfter(arg, "--memory-limit=")) |v| {
            options.memory_limit = try std.fmt.parseUnsigned(u64, v, 10);
            try exploration_args.append(allocator, arg);
        } else if (std.mem.startsWith(u8, arg, "--dictionary=") or std.mem.startsWith(u8, arg, "--seed=")) {
            try exploration_args.append(allocator, arg);
        } else if (std.mem.eql(u8, arg, "--print-final-stats")) {
            // The exploration worker always records final counters.
        } else if (std.mem.startsWith(u8, arg, "-")) {
            unknown_option = arg;
            return error.UnknownQualityOption;
        } else try positional.append(allocator, arg);
    }
    if (options.allow_increase and !std.mem.eql(u8, options.command, "accept")) return error.AllowIncreaseAppliesOnlyToAccept;
    if (time) |seconds| {
        options.campaign_deadline_ms = if (seconds == 0) null else try std.math.add(u64, try std.math.mul(u64, seconds, 1000), try std.math.add(u64, options.timeout_ms, 5000));
    } else if (has_runs) options.campaign_deadline_ms = null else options.campaign_deadline_ms = try std.math.add(u64, 65_000, options.timeout_ms);
    options.time_seconds = time;
    options.arguments = try positional.toOwnedSlice(allocator);
    options.exploration_options = try exploration_args.toOwnedSlice(allocator);
    if (std.mem.eql(u8, options.command, "run") or std.mem.eql(u8, options.command, "explore")) {
        if (options.arguments.len > 1) return error.TooManyCorpusDirectories;
        if (options.arguments.len == 1) options.corpus = options.arguments[0];
    }
    return options;
}

fn configuration(allocator: Allocator, options: Options) !Configuration {
    const exploring = commandIs(options.command, "run") or commandIs(options.command, "explore");
    var native_options: std.ArrayList([]const u8) = .empty;
    var bounded = false;
    if (exploring) {
        for (options.exploration_options) |argument| {
            const translations = .{
                .{ "--time=", "-max_total_time=" },
                .{ "--runs=", "-runs=" },
                .{ "--timeout=", "-timeout=" },
                .{ "--max-input-size=", "-max_len=" },
                .{ "--memory-limit=", "-rss_limit_mb=" },
                .{ "--dictionary=", "-dict=" },
                .{ "--seed=", "-seed=" },
            };
            inline for (translations) |translation| {
                if (valueAfter(argument, translation[0])) |value| {
                    try native_options.append(allocator, try std.fmt.allocPrint(allocator, "{s}{s}", .{ translation[1], value }));
                    if (comptime std.mem.eql(u8, translation[0], "--time=") or std.mem.eql(u8, translation[0], "--runs=")) bounded = true;
                }
            }
        }
        if (options.timeout_ms == 10_000) try native_options.append(allocator, "-timeout=10");
        if (!bounded) try native_options.append(allocator, "-max_total_time=60");
    }
    return .{
        .invocation_deadline_ms = options.timeout_ms,
        .campaign_deadline_ms = if (exploring) options.campaign_deadline_ms else null,
        .leak_detection = !options.no_detect_leaks,
        .detailed_capture = options.detailed,
        .corpus = if (exploring) options.corpus else null,
        .allow_unreached_goals = options.allow_unreached_goals,
        .exploration_options = try native_options.toOwnedSlice(allocator),
        .performance_options = try performanceOptions(allocator),
    };
}

fn commandIs(command: []const u8, expected: []const u8) bool {
    return std.mem.eql(u8, command, expected);
}

fn pathsOverlap(allocator: Allocator, left: []const u8, right: []const u8) !bool {
    const a = try canonicalPath(allocator, left);
    const b = try canonicalPath(allocator, right);
    return std.mem.eql(u8, a, b) or std.mem.eql(u8, a, "/") or std.mem.eql(u8, b, "/") or
        (std.mem.startsWith(u8, a, b) and a.len > b.len and a[b.len] == std.fs.path.sep) or
        (std.mem.startsWith(u8, b, a) and b.len > a.len and b[a.len] == std.fs.path.sep);
}

pub fn createReportDirectory(allocator: Allocator, override: ?[]const u8) ![]const u8 {
    const path = override orelse try std.fmt.allocPrint(allocator, ".roc-star/reports/{d}-{d}", .{ native.getpid(), monotonicMilliseconds() });
    if (override != null) {
        var dir = std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => {
                try std.Io.Dir.createDirPath(.cwd(), io(), path);
                return path;
            },
            else => return err,
        };
        defer dir.close(io());
        var iterator = dir.iterate();
        if (try iterator.next(io()) != null) return error.ReportDirectoryNotEmpty;
    } else try std.Io.Dir.createDirPath(.cwd(), io(), path);
    return path;
}

fn worker(allocator: Allocator, argc: usize, argv: [*][*:0]u8, adapter: Adapter) noreturn {
    if (argc < 5 or argc > 10) fail("invalid worker protocol");
    if (argc >= 8) time_limit.set(std.fmt.parseUnsigned(u64, std.mem.span(argv[7]), 10) catch fail("invalid worker protocol"));
    if (argc >= 9) attachHealth(std.mem.span(argv[8])) catch |err| failError(err);
    if (argc >= 7) worker_leaks = !commandIs(std.mem.span(argv[6]), "no-leaks");
    const input = readFile(allocator, std.mem.span(argv[2]), max_recording_len) catch |err| failError(err);
    const output = std.mem.span(argv[3]);
    const mode = std.mem.span(argv[4]);
    var capture: Capture = .normal;
    if (argc >= 6 and commandIs(std.mem.span(argv[5]), "detailed")) capture = .detailed;
    if (commandIs(mode, "show")) {
        const shown = adapter.show(allocator, input) catch |err| failError(err);
        atomicWrite(allocator, output, shown) catch |err| failError(err);
        std.c._exit(0);
    }
    if (!commandIs(mode, "run")) fail("invalid worker mode");
    if (argc == 10) memory_limit.set(std.fmt.parseUnsigned(u64, std.mem.span(argv[9]), 10) catch fail("invalid worker protocol"));
    if (!memory_limit.canBeKept()) fail("--memory-limit cannot be kept: this program needs more than that before it reads an input, or this system does not say how much a program uses");
    const result = adapter.run_one(allocator, input, capture) catch |err| failError(err);
    const observations = std.json.parseFromSlice(std.json.Value, allocator, result.observations_json, .{}) catch |err| failError(err);
    const diagnostic = if (result.diagnostics_json) |bytes| (std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch |err| failError(err)).value else null;
    const wire = WorkerWire{
        .format = worker_format,
        .metric_version = metric_version,
        .accepted = result.accepted,
        .reject_reason = result.reject_reason,
        .metric_valid = result.metric_valid,
        .trace_rules_passed = result.trace_rules_passed,
        .capture_complete = result.capture_complete,
        .observations = observations.value,
        .diagnostics = diagnostic,
        .goals_declared = result.goals_declared,
        .goals_reached = result.goals_reached,
        .trace = trace_facts,
    };
    const encoded = json(allocator, wire) catch |err| failError(err);
    atomicWrite(allocator, output, encoded) catch |err| failError(err);
    std.c._exit(0);
}

fn prepareWorker(allocator: Allocator, argc: usize, argv: [*][*:0]u8, adapter: Adapter) noreturn {
    if (argc != 3) fail("invalid preparation protocol");
    const examples = adapter.prepare_examples(allocator) catch |err| failError(err);
    validateExamples(examples) catch |err| failError(err);
    const goals: []const []const u8 = if (adapter.prepare_goals) |prepare| prepare(allocator) catch |err| failError(err) else &.{};
    validateGoals(goals) catch |err| failError(err);
    const encoded = json(allocator, PreparationWire{ .format = preparation_format, .examples = examples, .goals = goals }) catch |err| failError(err);
    if (encoded.len > max_json_len) fail("prepared example inventory exceeds transport budget");
    atomicWrite(allocator, std.mem.span(argv[2]), encoded) catch |err| failError(err);
    std.c._exit(0);
}

fn goalsWorker(allocator: Allocator, argc: usize, argv: [*][*:0]u8, adapter: Adapter) noreturn {
    if (argc != 3) fail("invalid goal inventory protocol");
    const goals: []const []const u8 = if (adapter.prepare_goals) |prepare| prepare(allocator) catch |err| failError(err) else &.{};
    validateGoals(goals) catch |err| failError(err);
    const encoded = json(allocator, GoalsWire{ .format = goals_format, .goals = goals }) catch |err| failError(err);
    atomicWrite(allocator, std.mem.span(argv[2]), encoded) catch |err| failError(err);
    std.c._exit(0);
}

/// The selected target's goals, in declaration order, read in a fresh
/// supervised process, for a command that prepares no examples (`validate`).
/// A worker's result names the goals its input reached and only counts the
/// rest, and a worker that fails names none. `output_path` is scratch,
/// removed before returning.
pub fn declaredGoals(allocator: Allocator, executable: []const u8, output_path: []const u8, log_path: []const u8, timeout_ms: u64) ![]const []const u8 {
    std.Io.Dir.cwd().deleteFile(io(), output_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io(), output_path) catch {};
    const argv = [_][]const u8{ executable, "__quality-goals", output_path };
    const termination = try runChild(allocator, &argv, log_path, time_limit.patience(timeout_ms));
    if (termination.timed_out) return error.GoalInventoryTimeout;
    if (!termination.passed()) return error.GoalInventoryFailed;
    const bytes = try readFile(allocator, output_path, max_json_len);
    const wire = (try std.json.parseFromSlice(GoalsWire, allocator, bytes, .{ .allocate = .alloc_always })).value;
    if (!std.mem.eql(u8, wire.format, goals_format)) return error.UnsupportedGoalInventoryFormat;
    try validateGoals(wire.goals);
    return wire.goals;
}

fn prepareSupervised(allocator: Allocator, executable: []const u8, report_dir: []const u8, log_path: []const u8, timeout_ms: u64) !PreparedInventory {
    const output = try std.fs.path.join(allocator, &.{ report_dir, "prepared-examples.json" });
    const arguments = [_][]const u8{ executable, "__quality-prepare", output };
    const log_start = try logSize(log_path);
    // A machine under load must not turn this into an error.
    const termination = try runChild(allocator, &arguments, log_path, time_limit.patience(timeout_ms));
    const span = LogSpan{ .offset = log_start, .length = (try logSize(log_path)) - log_start };
    const evidence = PreparationReport{ .status = if (termination.passed()) "passed" else "failed", .termination = termination, .finding_kind = try classifyFinding(allocator, log_path, span, termination), .log = span, .error_message = if (termination.timed_out) "ExamplePreparationTimeout" else if (termination.signal != null) "ExamplePreparationCrash" else if (!termination.passed()) "ExamplePreparationFailed" else null };
    if (!termination.passed()) return .{ .evidence = evidence };
    const bytes = try readFile(allocator, output, max_json_len);
    const prepared = try std.json.parseFromSlice(PreparationWire, allocator, bytes, .{ .allocate = .alloc_always });
    if (!std.mem.eql(u8, prepared.value.format, preparation_format)) return error.UnsupportedPreparationFormat;
    try validateExamples(prepared.value.examples);
    try validateGoals(prepared.value.goals);
    return .{ .examples = prepared.value.examples, .goals = prepared.value.goals, .evidence = evidence };
}

fn unsigned(value: std.json.Value) ?u64 {
    return switch (value) {
        .integer => |number| if (number >= 0) @intCast(number) else null,
        .number_string => |number| std.fmt.parseUnsigned(u64, number, 10) catch null,
        else => null,
    };
}

fn unsignedField(object: std.json.Value, name: []const u8) ?u64 {
    if (object != .object) return null;
    return unsigned(object.object.get(name) orelse return null);
}

fn wireValid(wire: WorkerWire) bool {
    if (!std.mem.eql(u8, wire.format, worker_format) or !std.mem.eql(u8, wire.metric_version, metric_version) or !wire.accepted or !wire.metric_valid or !wire.trace_rules_passed) return false;
    if (wire.observations != .array or wire.observations.array.items.len == 0) return false;
    for (wire.observations.array.items, 0..) |region, index| {
        if (region != .object) return false;
        const complete = region.object.get("complete") orelse return false;
        if (complete != .bool or !complete.bool) return false;
        const id = unsignedField(region, "id") orelse return false;
        const parent = unsignedField(region, "parent_id") orelse return false;
        const occurrence = unsignedField(region, "occurrence") orelse return false;
        const name = region.object.get("name") orelse return false;
        if (name != .string or name.string.len == 0 or id != index + 1 or parent >= id) return false;
        if (index == 0) {
            if (parent != 0 or occurrence != 1 or !std.mem.eql(u8, name.string, "$property")) return false;
        } else if (parent == 0) return false;
        var expected_occurrence: u64 = 1;
        for (wire.observations.array.items[0..index]) |previous| {
            if ((unsignedField(previous, "parent_id") orelse return false) == parent and std.mem.eql(u8, previous.object.get("name").?.string, name.string)) expected_occurrence += 1;
        }
        if (occurrence != expected_occurrence) return false;
        const stats = region.object.get("stats") orelse return false;
        if (stats != .object or stats.object.count() != 9) return false;
        inline for (.{ "allocs", "reallocs", "deallocs", "requested_bytes", "entry_live_allocs", "entry_live_bytes", "exit_live_allocs", "exit_live_bytes", "peak_live_bytes" }) |key| {
            _ = unsignedField(stats, key) orelse return false;
        }
        const entry_allocs = unsignedField(stats, "entry_live_allocs").?;
        const exit_allocs = unsignedField(stats, "exit_live_allocs").?;
        const allocs = unsignedField(stats, "allocs").?;
        const deallocs = unsignedField(stats, "deallocs").?;
        if (@as(u128, entry_allocs) + allocs != @as(u128, exit_allocs) + deallocs) return false;
        const peak_bytes = unsignedField(stats, "peak_live_bytes").?;
        if (peak_bytes < unsignedField(stats, "entry_live_bytes").? or peak_bytes < unsignedField(stats, "exit_live_bytes").?) return false;
    }
    return true;
}

/// `goals_declared` receives the size of the inventory the worker saw, when
/// it returned a result.
fn runExample(allocator: Allocator, executable: []const u8, example: Example, index: usize, report_dir: []const u8, log_path: []const u8, options: Options, adapter: Adapter, goals_declared: ?*u64, diag_out: ?*ExampleDiagnostics) !ExampleReport {
    const input_path = try std.fmt.allocPrint(allocator, "{s}/example-{d}.bin", .{ report_dir, index });
    const result_path = try std.fmt.allocPrint(allocator, "{s}/example-{d}.json", .{ report_dir, index });
    try writeFile(allocator, input_path, example.bytes);
    const shared_path = try std.fmt.allocPrint(allocator, "{s}/example-{d}.shared", .{ report_dir, index });
    const mapping = try mapHealth(allocator, shared_path, .ordinary);
    defer mapping.unmap();
    const health = mapping.health;
    const argv = [_][]const u8{ executable, "__quality-worker", input_path, result_path, "run", if (options.detailed) "detailed" else "normal", if (options.no_detect_leaks) "no-leaks" else "leaks", try milliseconds(allocator, options.timeout_ms), shared_path, try std.fmt.allocPrint(allocator, "{d}", .{options.memory_limit orelse 0}) };
    const log_start = try logSize(log_path);
    const started = monotonicMilliseconds();
    const termination = try runChild(allocator, &argv, log_path, inputDeadline(options.timeout_ms));
    emitModelStats(health);
    const log_span = LogSpan{ .offset = log_start, .length = (try logSize(log_path)) - log_start };
    const end = try ChildEnd.read(allocator, log_path, log_span, termination);
    var report = ExampleReport{ .name = example.name, .revision = example.revision, .input_sha256 = try hash(allocator, example.bytes), .input_path = input_path, .outcome = end.outcome(termination), .termination = termination, .duration_ms = if (suite_wire.active()) monotonicMilliseconds() - started else null, .finding_kind = end.finding(), .log = log_span };
    var diag: ExampleDiagnostics = .{ .walk_events_listed = health.walk_events_listed };
    if (health.observation_initialized != 0) if (adapter.original_snapshot) |snapshot| {
        const snapshot_json = try snapshot(allocator, &health.observation_storage);
        const trace_path = try std.fmt.allocPrint(allocator, "{s}/example-{d}-original-trace.json", .{ report_dir, index });
        try atomicWrite(allocator, trace_path, snapshot_json);
        report.diagnostics = (try std.json.parseFromSlice(std.json.Value, allocator, snapshot_json, .{})).value;
    };
    if (health.breadcrumb_length != 0 and health.breadcrumb_sequence % 2 == 0) {
        const count: usize = @intCast(@min(health.breadcrumb_length, health.breadcrumb.len));
        const raw = health.breadcrumb[0..count];
        if (parseModelSnapshot(raw)) |snap| {
            diag.walk_snapshot = .{
                .phase = snap.phase,
                .depth = snap.depth,
                .state = try allocator.dupe(u8, snap.state),
                .event = try allocator.dupe(u8, snap.event),
                .trace = try allocator.dupe(u8, snap.trace),
            };
        } else {
            diag.raw_breadcrumbs = try allocator.dupe(u8, raw);
            if (suite_wire.active()) {
                report.breadcrumbs = std.json.parseFromSliceLeaky(std.json.Value, allocator, raw, .{ .allocate = .alloc_always }) catch null;
            }
        }
    }
    if (!termination.passed()) {
        if (health.model_mode == 1 and diag.walk_snapshot == null) {
            const prefix = try std.fmt.allocPrint(allocator, "example-{d}", .{index});
            diag.walk_snapshot = runWalkDiagnosticReplay(allocator, executable, input_path, report_dir, prefix, options.timeout_ms);
        }
        if (diag_out) |out| out.* = diag;
        return report;
    }
    const bytes = readFile(allocator, result_path, max_json_len) catch {
        report.outcome = "incomplete_observations";
        report.finding_kind = "invalid_observation";
        if (diag_out) |out| out.* = diag;
        return report;
    };
    const parsed = std.json.parseFromSlice(WorkerWire, allocator, bytes, .{ .allocate = .alloc_always }) catch {
        report.outcome = "invalid_observations";
        report.finding_kind = "invalid_observation";
        if (diag_out) |out| out.* = diag;
        return report;
    };
    const wire = parsed.value;
    diag.reject_reason = wire.reject_reason;
    report.metric_valid = wire.metric_valid;
    report.trace_rules_passed = wire.trace_rules_passed;
    report.capture_complete = wire.capture_complete;
    report.observations = wire.observations;
    if (wire.diagnostics != null) report.diagnostics = wire.diagnostics;
    // Only a kept input reaches a goal; a rejected one is outside the domain.
    report.goals_reached = if (wire.accepted) wire.goals_reached else &.{};
    if (goals_declared) |declared| declared.* = wire.goals_declared;
    report.outcome = if (!wire.accepted) "rejected" else if (!wire.metric_valid) "invalid_metrics" else if (!wire.trace_rules_passed) "trace_violation" else if (!wireValid(wire)) "incomplete_observations" else "passed";
    report.finding_kind = if (!wire.accepted) null else if (!wire.metric_valid) "invalid_observation" else if (!wire.trace_rules_passed) "trace_violation" else if (!wireValid(wire)) "invalid_observation" else null;
    if (!wire.accepted) if (wire.trace) |facts| if (facts.undecided) |why| {
        report.outcome = "undecided";
        report.undecided = why;
    };
    if (example.shown_sha256.len != 0 and !diag.reject_reason.isDecodeFailure()) {
        diag.shown_mismatch = checkShownDrift(allocator, executable, example, input_path, report_dir, index, log_path, options.timeout_ms);
    }
    if (diag_out) |out| out.* = diag;
    return report;
}

/// How one saved input fared under `runSavedInput`.
pub const SavedInputRun = struct {
    /// `passed`, or why not, in the words of `ExampleReport.outcome`.
    outcome: []const u8,
    finding_kind: ?[]const u8 = null,
    exit_code: ?u8 = null,
    signal: ?u32 = null,
    timed_out: bool = false,
    duration_ms: u64 = 0,
    reject_reason: RejectReason = .none,
    goals_declared: u64 = 0,
    goals_reached: []const []const u8 = &.{},
    /// The failure lines the worker wrote, or its last lines when none is
    /// marked as one.
    messages: []const []const u8 = &.{},
    /// How a trace target accepted the recording, when it said.
    trace: ?TraceFacts = null,
    log_offset: u64 = 0,
    log_length: u64 = 0,

    pub fn passed(self: SavedInputRun) bool {
        return commandIs(self.outcome, "passed");
    }
};

/// Run the input at `input_path` in a fresh supervised worker, as `replay`
/// does, for a command that checks many inputs in one invocation
/// (`validate`). The worker reads the caller's file, so nothing is copied,
/// and maps no shared `Health` file: that file is 3.3 MB for each input and
/// serves crash snapshots this caller does not report. `result_path` is
/// scratch, removed before returning.
pub fn runSavedInput(allocator: Allocator, executable: []const u8, input_path: []const u8, result_path: []const u8, log_path: []const u8, timeout_ms: u64, detect_leaks: bool) !SavedInputRun {
    // A result left by an earlier worker must never be read as this one's.
    std.Io.Dir.cwd().deleteFile(io(), result_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io(), result_path) catch {};
    const argv = [_][]const u8{ executable, "__quality-worker", input_path, result_path, "run", "normal", if (detect_leaks) "leaks" else "no-leaks", try milliseconds(allocator, timeout_ms) };
    const log_start = try logSize(log_path);
    const started = monotonicMilliseconds();
    const termination = try runChild(allocator, &argv, log_path, inputDeadline(timeout_ms));
    const span = LogSpan{ .offset = log_start, .length = (try logSize(log_path)) - log_start };
    const end = try ChildEnd.read(allocator, log_path, span, termination);
    var run = SavedInputRun{
        .outcome = end.outcome(termination),
        // Its caller reports a run that proves nothing as an error.
        .finding_kind = if (end.cause == .stopped) "infrastructure_error" else end.kind,
        .exit_code = termination.exit_code,
        .signal = termination.signal,
        .timed_out = commandIs(end.kind orelse "", "timeout"),
        .duration_ms = monotonicMilliseconds() - started,
        .log_offset = span.offset,
        .log_length = span.length,
    };
    const facts = logFacts(allocator, log_path, span);
    run.messages = if (end.cause == .stopped) try allocator.dupe([]const u8, &.{end.why(allocator)}) else if (facts.messages.len != 0) facts.messages else facts.tail;
    if (!termination.passed()) return run;
    const bytes = readFile(allocator, result_path, max_json_len) catch {
        run.outcome = "incomplete_observations";
        run.finding_kind = "invalid_observation";
        return run;
    };
    const wire = (std.json.parseFromSlice(WorkerWire, allocator, bytes, .{ .allocate = .alloc_always }) catch {
        run.outcome = "invalid_observations";
        run.finding_kind = "invalid_observation";
        return run;
    }).value;
    run.reject_reason = wire.reject_reason;
    run.goals_declared = wire.goals_declared;
    run.trace = wire.trace;
    // As in `runExample`: only a kept input reaches a goal.
    run.goals_reached = if (wire.accepted) wire.goals_reached else &.{};
    run.outcome = if (!wire.accepted) "rejected" else if (!wire.metric_valid) "invalid_metrics" else if (!wire.trace_rules_passed) "trace_violation" else if (!wireValid(wire)) "incomplete_observations" else "passed";
    run.finding_kind = if (!wire.accepted) null else if (!wire.metric_valid) "invalid_observation" else if (!wire.trace_rules_passed) "trace_violation" else if (!wireValid(wire)) "invalid_observation" else null;
    return run;
}

/// The SHA-256 of each input exploration starts from, so a goal the saved
/// corpus reached is not reported as one the search found.
fn corpusDigests(allocator: Allocator, corpus: []const u8) ![]const [32]u8 {
    var digests: std.ArrayList([32]u8) = .empty;
    var directory = try std.Io.Dir.cwd().openDir(io(), corpus, .{ .iterate = true });
    defer directory.close(io());
    var iterator = directory.iterate();
    while (try iterator.next(io())) |entry| {
        if (entry.kind != .file) continue;
        const path = try std.fs.path.join(allocator, &.{ corpus, entry.name });
        const bytes = readFile(std.heap.c_allocator, path, max_input_len) catch continue;
        defer std.heap.c_allocator.free(bytes);
        try digests.append(allocator, try hashBytes(bytes));
    }
    return digests.toOwnedSlice(allocator);
}

fn containsDigest(digests: []const [32]u8, digest: [32]u8) bool {
    for (digests) |candidate| if (std.mem.eql(u8, &candidate, &digest)) return true;
    return false;
}

fn milliseconds(allocator: Allocator, count: u64) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{d}", .{count});
}

/// How long to wait for a worker that holds its one input to `limit` itself.
fn inputDeadline(limit: u64) u64 {
    return time_limit.patience(limit) +| 10_000;
}

/// Why nothing is known about the input that ran when the campaign's time was
/// up, or null when none ran for long.
fn cutShort(allocator: Allocator, health: *const Health, limit: u64) !?[]const u8 {
    if (@atomicLoad(u64, &health.attempted, .acquire) <= @atomicLoad(u64, &health.accepted, .acquire) + @atomicLoad(u64, &health.rejected, .acquire)) return null;
    const wall = @atomicLoad(u64, &health.input_used.wall_ms, .acquire);
    if (wall < limit) return null;
    const cpu = @atomicLoad(u64, &health.input_used.cpu_ms, .acquire);
    const after = @as(f64, @floatFromInt(wall)) / 1000;
    if (cpu == time_limit.unknown) return try std.fmt.allocPrint(allocator, "the time ran out while one input had been running for {d:.1} s; replay it to see whether it ends", .{after});
    return try std.fmt.allocPrint(allocator, "the time ran out while one input had been running for {d:.1} s, of which it got {d:.1} s of processor time; replay it to see whether it ends", .{ after, @as(f64, @floatFromInt(cpu)) / 1000 });
}

fn exploration(allocator: Allocator, executable: []const u8, report_dir: []const u8, log_path: []const u8, options: Options, examples: []const Example, tally: GoalTally, adapter: Adapter, diag_out: ?*ExplorationDiagnostics) !ExplorationReport {
    try std.Io.Dir.createDirPath(.cwd(), io(), options.corpus);
    // Source-authored examples are real seeds. Their declarations are checked
    // independently, so a corpus merge may drop these copies without losing tests.
    for (examples) |example| {
        const digest = try hash(allocator, example.bytes);
        const seed_path = try std.fs.path.join(allocator, &.{ options.corpus, digest });
        try writeFile(allocator, seed_path, example.bytes);
    }
    const shared_path = try std.fs.path.join(allocator, &.{ report_dir, "original-run.shared" });
    const mapping = try mapHealth(allocator, shared_path, if (suite_wire.active()) .with_regions else .ordinary);
    defer mapping.unmap();
    const health = mapping.health;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(allocator, &.{ executable, "__quality-explore", shared_path, options.corpus });
    try argv.appendSlice(allocator, options.exploration_options);
    if (options.timeout_ms == 10_000) try argv.append(allocator, "--timeout=10");
    const failures = try std.fs.path.join(allocator, &.{ report_dir, "failures" });
    try argv.append(allocator, try std.fmt.allocPrint(allocator, "--artifact-dir={s}", .{failures}));
    const witnesses = try std.fs.path.join(allocator, &.{ report_dir, "goals" });
    var corpus: []const [32]u8 = &.{};
    if (tally.goals.len != 0) {
        try std.Io.Dir.createDirPath(.cwd(), io(), witnesses);
        try argv.append(allocator, try std.fmt.allocPrint(allocator, "--goal-dir={s}", .{witnesses}));
        corpus = try corpusDigests(allocator, options.corpus);
    }
    try argv.append(allocator, "--print-final-stats");
    const log_start = try logSize(log_path);
    var progress: CoverageProgress = .{
        .health = health,
        .offset = log_start,
        .allocator = allocator,
        .tally = &tally,
        .witnesses = witnesses,
        .initial_corpus = corpus,
        .required = !options.allow_unreached_goals,
    };
    const termination = try runChildObserved(allocator, argv.items, log_path, options.campaign_deadline_ms, &progress);
    emitModelStats(health);
    emitRegionSummaries(mapping.regions);
    const log_span = LogSpan{ .offset = log_start, .length = (try logSize(log_path)) - log_start };
    var report = ExplorationReport{
        .attempted = @atomicLoad(u64, &health.attempted, .acquire),
        .accepted = @atomicLoad(u64, &health.accepted, .acquire),
        .rejected = @atomicLoad(u64, &health.rejected, .acquire),
        .termination = termination,
        .log = log_span,
    };
    report.coverage_counters = health.coverage_read;
    const blind = missingFeedback(health);
    const campaign_end = try ChildEnd.read(allocator, log_path, log_span, termination);
    const judged = judge(.{
        .end = campaign_end,
        .timed_out = termination.timed_out,
        .attempted = report.attempted,
        .accepted = report.accepted,
        .why = if (termination.timed_out) try cutShort(allocator, health, options.timeout_ms) else if (campaign_end.cause == .stopped) campaign_end.why(allocator) else null,
        .blind = blind,
        .sparse = try fewKept(allocator, report.attempted, report.accepted),
        .growth = try unjudgedGrowth(allocator, health),
    });
    report.status = judged.status();
    report.finding_kind = judged.kind;
    // The worker counted inputs it kept, so the tally stands however it ended.
    // An inventory of another size means it never reached its first input.
    if (health.goal_count == tally.goals.len) for (tally.goals, 0..) |goal, index| {
        const record = health.goals[index];
        const inputs = @atomicLoad(u64, &health.goals[index].inputs, .acquire);
        if (inputs == 0) continue;
        const path = try goalWitnessPath(allocator, witnesses, index);
        const saved = record.witness_saved != 0 and if (readFile(allocator, path, max_input_len)) |bytes| std.mem.eql(u8, &(try hashBytes(bytes)), &record.first_sha256) else |_| false;
        tally.count(goal.name, .{
            .source = if (containsDigest(corpus, record.first_sha256)) "corpus" else "exploration",
            .attempt = record.first_attempt,
            .input_path = if (saved) path else null,
            .input_sha256 = try allocator.dupe(u8, &std.fmt.bytesToHex(record.first_sha256, .lower)),
            .input_length = record.first_length,
        }, inputs);
    };
    if (health.observation_initialized != 0) if (adapter.original_snapshot) |snapshot| {
        const original_path = try std.fs.path.join(allocator, &.{ report_dir, "original-trace.json" });
        try atomicWrite(allocator, original_path, try snapshot(allocator, &health.observation_storage));
        report.original_trace = original_path;
        report.original_trace_input_matches = health.observation_input_sequence == health.input_sequence and health.input_sequence % 2 == 0;
        if (!termination.passed() and report.original_trace_input_matches and report.finding_kind != null and std.mem.eql(u8, report.finding_kind.?, "invalid_observation")) {
            const snapshot_value = (try std.json.parseFromSlice(std.json.Value, allocator, try snapshot(allocator, &health.observation_storage), .{})).value;
            if (snapshot_value == .object) if (snapshot_value.object.get("trace_rules_passed")) |passed| {
                if (passed == .bool and !passed.bool) report.finding_kind = "trace_violation";
            };
        }
    };
    // The child is terminated before reads, so no concurrent writer remains.
    // A killed writer can leave an odd sequence: mark that capture incomplete.
    if (health.attempted != 0) {
        const input_path = try std.fs.path.join(allocator, &.{ report_dir, "original-input.bin" });
        const count: usize = @intCast(@min(health.input_captured, health.input.len));
        try writeFile(allocator, input_path, health.input[0..count]);
        report.original_input = input_path;
        report.original_input_length = health.input_length;
        report.original_input_sha256 = try allocator.dupe(u8, &std.fmt.bytesToHex(health.input_sha256, .lower));
        report.original_input_complete = health.input_sequence % 2 == 0 and health.input_captured == health.input_length;
    }
    if (health.breadcrumb_length != 0) {
        const count: usize = @intCast(@min(health.breadcrumb_length, health.breadcrumb.len));
        const raw = health.breadcrumb[0..count];
        if (health.breadcrumb_sequence % 2 == 0) {
            if (parseModelSnapshot(raw)) |snap| {
                const msnp_path = try std.fs.path.join(allocator, &.{ report_dir, "walk-snapshot.msnp" });
                try writeFile(allocator, msnp_path, raw);
                if (diag_out) |out| {
                    out.walk_snapshot = .{
                        .phase = snap.phase,
                        .depth = snap.depth,
                        .state = try allocator.dupe(u8, snap.state),
                        .event = try allocator.dupe(u8, snap.event),
                        .trace = try allocator.dupe(u8, snap.trace),
                    };
                }
            } else {
                const breadcrumb_path = try std.fs.path.join(allocator, &.{ report_dir, "original-breadcrumbs.json" });
                try writeFile(allocator, breadcrumb_path, raw);
                report.breadcrumbs = breadcrumb_path;
                report.breadcrumb_complete = health.breadcrumb_truncated == 0;
                if (diag_out) |out| out.raw_breadcrumbs = try allocator.dupe(u8, raw);
            }
        } else {
            const breadcrumb_path = try std.fs.path.join(allocator, &.{ report_dir, "original-breadcrumbs.json" });
            try writeFile(allocator, breadcrumb_path, raw);
            report.breadcrumbs = breadcrumb_path;
            report.breadcrumb_complete = false;
        }
    }
    if (diag_out) |out| {
        out.missing_feedback = if (judged.outcome == .inconclusive) blind else null;
        out.reason = judged.reason;
        out.host_failed = judged.outcome == .infrastructure_error;
        const decode_rej = @min(report.rejected, @atomicLoad(u64, &health.decode_rejected, .acquire));
        out.decode_rejected = decode_rej;
        out.property_rejected = report.rejected - decode_rej;
        out.model_mode = health.model_mode;
        out.model_outside = health.model_outside;
        out.walk_events_listed = health.walk_events_listed;
        out.model_outside_rules = health.model_outside_rules;
        out.last_new_edge_ms = progress.last_new_edge_ms;
        out.elapsed_ms = progress.elapsed_ms;
        const unmatched_total: usize = @intCast(@min(64, @atomicLoad(u64, &health.unmatched_mark_count, .acquire)));
        if (unmatched_total > 0) {
            const list = try allocator.alloc([]const u8, unmatched_total);
            for (0..unmatched_total) |idx| {
                const len: usize = @min(health.unmatched_mark_lengths[idx], max_goal_name_bytes);
                list[idx] = try allocator.dupe(u8, health.unmatched_marks[idx][0..len]);
            }
            out.unmatched_marks = list;
        }
        if (!termination.passed() and out.model_mode == 1 and out.walk_snapshot == null and report.original_input != null and report.original_input_complete) {
            out.walk_snapshot = runWalkDiagnosticReplay(allocator, executable, report.original_input.?, report_dir, "exploration", options.timeout_ms);
        }
    }
    report.worst_case_summary = try worstCaseSummary(allocator, try performanceOptions(allocator));
    return report;
}

/// How many unreached goals the console names; the report names them all.
const printed_goal_limit = 8;

/// Which events the walks of this target cannot choose, or null when a byte
/// can choose any of them.
fn walkLimit(allocator: Allocator, diag: ReportDiagnostics) !?[]const u8 {
    var listed = diag.exploration.walk_events_listed;
    for (diag.examples) |example| listed = @max(listed, example.walk_events_listed);
    if (listed <= 256) return null;
    return try std.fmt.allocPrint(allocator, "A state of the walk enables {d} events, and a byte can choose only the first 256 of them. The others were not tried from there. Use `Model.apply_target`, whose `decode` can make any event", .{listed});
}

fn printResult(allocator: Allocator, report: Report, report_dir: []const u8, diag: ReportDiagnostics) !void {
    var message: std.ArrayList(u8) = .empty;
    if (commandIs(report.outcome, nothing_to_check)) {
        for (diag.failure.?.next) |next| try message.print(allocator, "To {s}: {s}\n", .{ next[0], next[1] });
        try message.print(allocator, "Report: {s}/report.json\n", .{report_dir});
        return writeFd(2, message.items);
    }
    try message.print(allocator, "{s}: {s}; baseline {s}; examples {d}; exploration {s} (attempted {d}, accepted {d}, rejected {d})", .{ report.target, report.outcome, report.baseline_status, report.examples.len, report.exploration.status, report.exploration.attempted, report.exploration.accepted, report.exploration.rejected });
    if (report.goals.declared != 0) try message.print(allocator, "; {s} {d} of {d} goals", .{ if (commandIs(report.goals.status, "not_graded")) "this input reached" else "reached", report.goals.reached, report.goals.declared });
    try message.append(allocator, '\n');
    for (diag.examples) |ex| {
        if (ex.shown_mismatch) |drift| {
            if (drift.show_failed) {
                try message.print(allocator, "Warning: saved example '{s}' has shown_sha256={s} but show failed (saved_example_drift)\n", .{ drift.example, drift.expected_sha256 });
            } else {
                const exp_prefix = drift.expected_sha256[0..@min(drift.expected_sha256.len, 12)];
                const act_prefix = drift.actual_sha256[0..@min(drift.actual_sha256.len, 12)];
                try message.print(allocator, "Warning: saved example '{s}' rendered differently than its recorded shown_sha256 (saved_example_drift: expected {s}, got {s})\n", .{ drift.example, exp_prefix, act_prefix });
            }
        }
        if (ex.reject_reason.isDecodeFailure()) {
            try message.print(allocator, "Note: rejected example failed binary decode ({s})\n", .{@tagName(ex.reject_reason)});
        }
    }
    if (highRejectionRate(report.exploration)) {
        try message.print(allocator, "Caveat: exploration rejected {d} of {d} inputs ({d} decode, {d} property)\n", .{ report.exploration.rejected, report.exploration.attempted, diag.exploration.decode_rejected, diag.exploration.property_rejected });
    }
    for (report.limits) |limit| try message.print(allocator, "Limit: {s}\n", .{limit});
    if (report.goals.unreached.len != 0) try message.print(allocator, "Never reached ({d}):\n", .{report.goals.unreached.len});
    for (report.goals.unreached, 0..) |goal, index| {
        if (index == printed_goal_limit) {
            try message.print(allocator, "  and {d} more, listed in summary.md\n", .{report.goals.unreached.len - index});
            break;
        }
        try message.print(allocator, "  {s}\n", .{goal});
    }
    try baselineConsole(allocator, report, &message);
    if (diag.failure) |failure| try failureConsole(allocator, failure, report_dir, &message);
    // One replayed input is no campaign, so it is told what it reached.
    if (commandIs(report.goals.status, "not_graded") and report.examples.len == 1) {
        const reached = report.examples[0].goals_reached orelse &.{};
        if (reached.len != 0) try message.appendSlice(allocator, "Reached:\n");
        for (reached) |goal| try message.print(allocator, "  {s}\n", .{goal});
    }
    try message.print(allocator, "Report: {s}/report.json\n", .{report_dir});
    writeFd(2, message.items);
}

/// Why the campaign did not pass, the input it did not pass on, and what to run.
fn failureConsole(allocator: Allocator, failure: Failure, report_dir: []const u8, message: *std.ArrayList(u8)) !void {
    const line_limit = 1500;
    if (failure.messages.len == 0 and !failure.listed) try message.print(allocator, "Why: {s}\n", .{failure.reason});
    for (failure.messages) |line| {
        try message.appendSlice(allocator, agent.cut(line, line_limit));
        if (line.len > line_limit) try message.print(allocator, " ... ({d} more bytes in {s}/run.log)", .{ line.len - line_limit, report_dir });
        try message.append(allocator, '\n');
    }
    if (failure.shown) |shown| {
        const limit = 2000;
        try message.print(allocator, "Input: {s}", .{agent.cut(shown, limit)});
        if (shown.len > limit) try message.print(allocator, " ... ({d} more bytes)", .{shown.len - limit});
        try message.append(allocator, '\n');
    }
    if (failure.input_path) |path| try message.print(allocator, "Input file: {s}\n", .{path});
    if (failure.next.len != 0) try message.appendSlice(allocator, "Next:\n");
    for (failure.next) |next| try message.print(allocator, "  {s}: {s}\n", .{ next[0], next[1] });
}

/// A name for a file made from the input at `path` that no other input has.
fn inputName(allocator: Allocator, path: []const u8) []const u8 {
    const digest = hash(allocator, readFile(allocator, path, max_recording_len) catch path) catch return "input";
    return digest[0..12];
}

fn minimizedPath(allocator: Allocator, path: []const u8) []const u8 {
    return std.fmt.allocPrint(allocator, ".roc-star/minimized/{s}.bin", .{inputName(allocator, path)}) catch ".roc-star/minimized/input.bin";
}

fn retainedName(allocator: Allocator, path: []const u8) []const u8 {
    return std.fmt.allocPrint(allocator, "--name=input-{s}", .{inputName(allocator, path)}) catch "--name=input";
}

/// Whether the minimizer can keep a failure of this kind: it runs the input
/// in one process and keeps what ends that process.
pub fn canMinimize(kind: []const u8) bool {
    if (recorded_input) return false;
    for ([_][]const u8{ "roc_crash", "assertion", "performance_budget", "leak", "trace_violation", "invalid_observation", "native_crash", "unknown" }) |known| if (commandIs(kind, known)) return true;
    return false;
}

fn inputReason(allocator: Allocator, kind: ?[]const u8, messages: []const []const u8, trace: ?std.json.Value) ![]const u8 {
    if (kind) |known| if (commandIs(known, "trace_violation")) if (try suite_reasons.brokenTraceRule(allocator, trace)) |why| return why;
    return verdicts.reason(allocator, kind, messages);
}

/// What gives the targets of a report with nothing to check a result.
fn nothingNext(allocator: Allocator, report: Report) ![]const [2][]const u8 {
    const flag: []const []const u8 = if (agent.enabled) &.{agent.flag} else &.{};
    if (!checks_apply) {
        const names = try allocator.alloc([]const u8, report.nothing_to_check.len);
        for (names, report.nothing_to_check) |*name, one| name.* = one.target;
        return try allocator.dupe([2][]const u8, &.{.{ "measure it", commands.line(allocator, concat(allocator, concat(allocator, &.{ display_executable, "bench" }, names), flag)) }});
    }
    const wanted: []const []const u8 = if (recorded_input) &.{ "validate", "DB", "--query-file=QUERY.sql" } else &.{"run"};
    return try allocator.dupe([2][]const u8, &.{.{ if (recorded_input) "check the recordings a query makes from a database" else "search for a failing input", agentCommand(allocator, report.target, concat(allocator, wanted, flag)) }});
}

/// What `report` failed on, or null when it passed. Rendering the input starts
/// the target once more, so it is asked for only where it is shown.
fn describeFailure(allocator: Allocator, report: Report, report_dir: []const u8, render: bool) !?Failure {
    if (commandIs(report.outcome, "passed")) return null;
    if (commandIs(report.outcome, nothing_to_check)) return .{ .reason = report.error_message.?, .next = try nothingNext(allocator, report) };
    const log_path = try std.fs.path.join(allocator, &.{ report_dir, "run.log" });
    const single_input = commandIs(report.command, "replay") or commandIs(report.command, "measure");
    const stopped = commandIs(report.outcome, "inconclusive");
    for (report.examples) |example| {
        if (stopped and commandIs(example.outcome, "stopped")) return try failureOn(allocator, report, .{
            .reason = report.error_message orelse stopped_reason,
            .input_path = if (single_input) example.name else example.input_path,
        }, "rejected", !single_input, false);
        if (example.undecided) |why| {
            // An example that failed says more.
            if (!stopped) continue;
            return .{ .reason = if (single_input) why else try std.fmt.allocPrint(allocator, "example {s}: {s}", .{ example.name, why }), .input_path = if (single_input) example.name else example.input_path };
        }
        if (example.finding_kind == null and !commandIs(example.outcome, "rejected")) continue;
        const messages = logFacts(allocator, log_path, example.log).messages;
        const reason = try inputReason(allocator, example.finding_kind, messages, example.diagnostics);
        return try failureOn(allocator, report, .{
            .reason = if (single_input) reason else try std.fmt.allocPrint(allocator, "example {s}: {s}", .{ example.name, reason }),
            .messages = messages,
            .input_path = if (single_input) example.name else example.input_path,
        }, example.finding_kind orelse "rejected", !single_input, render);
    }
    if (commandIs(report.exploration.status, "finding")) {
        const facts = logFacts(allocator, log_path, report.exploration.log orelse .{});
        const kind = report.exploration.finding_kind orelse "unknown";
        const complete = if (report.exploration.original_input_complete) report.exploration.original_input else null;
        const trace: ?std.json.Value = if (report.exploration.original_trace) |path| (if (readFile(allocator, path, max_json_len)) |bytes| std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always }) catch null else |_| null) else null;
        return try failureOn(allocator, report, .{ .reason = try inputReason(allocator, kind, facts.messages, trace), .messages = facts.messages, .input_path = facts.witness orelse complete }, kind, true, render);
    }
    // The input that was running when the campaign was stopped is a lead.
    if (stopped and report.exploration.original_input_complete) if (report.exploration.termination) |ended| if (!ended.passed())
        return try failureOn(allocator, report, .{ .reason = report.error_message orelse stopped_reason, .input_path = report.exploration.original_input }, "rejected", true, false);
    if (report.error_message) |message| {
        const said = if (commandIs(report.outcome, "infrastructure_error") and report.preparation.error_message != null) logFacts(allocator, log_path, report.preparation.log orelse .{}).messages else &.{};
        return .{ .reason = if (said.len != 0) try verdicts.reason(allocator, "infrastructure_error", said) else message, .messages = said };
    }
    const comparison = report.baseline_comparison;
    if (comparison.exceeded.len != 0) return .{ .reason = try std.fmt.allocPrint(allocator, "example {s} allocates more than the accepted baseline", .{comparison.exceeded[0].example}) };
    if (comparison.changed_examples.len != 0) return .{ .reason = try std.fmt.allocPrint(allocator, "example {s} has no accepted baseline for its present input", .{comparison.changed_examples[0].example}) };
    if (report.goals.unreached.len != 0) {
        const longer = try allocator.dupe([2][]const u8, &.{.{ "search for longer", agentCommand(allocator, report.target, &.{ "run", "--time=300" }) }});
        return .{ .reason = try std.fmt.allocPrint(allocator, "never reached: {s}", .{joinNames(allocator, report.goals.unreached, 20)}), .listed = true, .next = if (recorded_input) &.{} else longer };
    }
    if (report.exploration.accepted == 0) return .{ .reason = "every input was rejected, so nothing was tested" };
    return .{ .reason = "The run ended without saying why" };
}

/// Whether `minimize` and `retain` take an input of this size.
fn retainable(path: []const u8) bool {
    return (std.Io.Dir.cwd().statFile(io(), path, .{}) catch return false).size <= max_input_len;
}

/// Whether a growth limit was broken: by many inputs together, so no replay of
/// one can show it.
fn isGrowth(messages: []const []const u8) bool {
    return messages.len != 0 and std.mem.startsWith(u8, messages[0], "[roc-star budget exceeded] growth");
}

fn hasBytes(path: []const u8) bool {
    return (std.Io.Dir.cwd().statFile(io(), path, .{}) catch return false).size > 0;
}

fn failureOn(allocator: Allocator, report: Report, failure: Failure, kind: []const u8, replayable: bool, render: bool) !Failure {
    var result = failure;
    const path = failure.input_path orelse return result;
    if (render) result.shown = renderShown(allocator, path);
    var next: std.ArrayList([2][]const u8) = .empty;
    const budgets = concat(allocator, budgetArguments(allocator), timeArguments(allocator, report));
    const alone = !isGrowth(failure.messages);
    if (replayable and alone) try next.append(allocator, .{ "replay it", agentCommand(allocator, report.target, replayArguments(allocator, report, path)) });
    // The minimizer runs inputs as exploration does, without crash probes.
    const probed = for (failure.messages) |line| {
        if (std.mem.startsWith(u8, line, "[roc crashed] crash contract ")) break true;
    } else false;
    if (alone and !probed and canMinimize(kind) and retainable(path) and hasBytes(path)) try next.append(allocator, .{ "find a smaller input", agentCommand(allocator, report.target, concat(allocator, &.{ "minimize", path, minimizedPath(allocator, path) }, budgets)) });
    if (!commandIs(kind, "rejected") and retainable(path)) try next.append(allocator, .{ "keep it as an example", agentCommand(allocator, report.target, &.{ "retain", path, retainedName(allocator, path), "--output=.roc-star/retained" }) });
    result.next = next.items;
    return result;
}

/// The verdict on stdout of the commands that give one (verdict.zig).
fn printVerdict(allocator: Allocator, report: Report, failure: ?Failure) !void {
    if (commandIs(report.outcome, nothing_to_check)) return verdicts.say(try verdicts.formatNothing(allocator, emptyOf(report), report.nothing_to_check));
    for ([_][]const u8{ "check", "run", "replay" }) |command| {
        if (commandIs(report.command, command)) break;
    } else return;
    const word: verdicts.Verdict = if (commandIs(report.outcome, "passed")) .passed else if (commandIs(report.outcome, "inconclusive")) .inconclusive else if (commandIs(report.outcome, "infrastructure_error")) .@"error" else .failed;
    verdicts.say(try verdicts.format(allocator, report.target, word, if (failure) |f| f.reason else null, if (failure) |f| f.shown else null));
    verdicts.say(try verdicts.formatUnchecked(allocator, report.nothing_to_check));
}

/// A goal name inside a Markdown table cell or list item.
fn markdownText(allocator: Allocator, text: []const u8) ![]const u8 {
    var escaped: std.ArrayList(u8) = .empty;
    for (text) |byte| {
        if (byte == '|' or byte == '`' or byte == '\\') try escaped.append(allocator, '\\');
        try escaped.append(allocator, if (byte == '\n' or byte == '\r') ' ' else byte);
    }
    return escaped.toOwnedSlice(allocator);
}

/// The Goals section of `summary.md`. Goals never reached come first, as the
/// part a reader acts on, and each goal appears once: unreached ones in the
/// list, reached ones in the table.
fn goalSummary(allocator: Allocator, goals: GoalsReport) ![]const u8 {
    if (goals.declared == 0) return "";
    var text: std.ArrayList(u8) = .empty;
    try text.print(allocator, "\n## Goals\n\nReached {d} of {d} declared {s}.", .{ goals.reached, goals.declared, if (goals.declared == 1) "goal" else "goals" });
    if (goals.unreached.len != 0) {
        try text.appendSlice(allocator, if (goals.required) " A campaign that breaks no rule and leaves a goal unreached is `inconclusive`." else " Unreached goals do not change this outcome.");
        try text.print(allocator, "\n\nNever reached ({d}):\n\n", .{goals.unreached.len});
        for (goals.unreached) |goal| try text.print(allocator, "- {s}\n", .{try markdownText(allocator, goal)});
    } else try text.append(allocator, '\n');
    if (goals.reached == 0) return text.toOwnedSlice(allocator);
    try text.appendSlice(allocator, "\n| Reached goal | Kept inputs | First reached by | Witness |\n| --- | ---: | --- | --- |\n");
    for (goals.inventory) |goal| {
        const first = goal.first orelse continue;
        const by = if (first.example) |example|
            try std.fmt.allocPrint(allocator, "example {s}", .{try markdownText(allocator, example)})
        else
            try std.fmt.allocPrint(allocator, "{s} input {d}", .{ if (commandIs(first.source, "corpus")) "corpus" else "exploration", first.attempt orelse 0 });
        const witness = if (first.input_path) |path| try std.fmt.allocPrint(allocator, "`{s}`", .{try markdownText(allocator, path)}) else "not saved";
        try text.print(allocator, "| {s} | {d} | {s} | {s} |\n", .{ try markdownText(allocator, goal.name), goal.inputs, by, witness });
    }
    return text.toOwnedSlice(allocator);
}

fn writeReportFiles(allocator: Allocator, report: Report, report_dir: []const u8, diag: ReportDiagnostics) !void {
    const path = try std.fs.path.join(allocator, &.{ report_dir, "report.json" });
    try atomicWrite(allocator, path, try json(allocator, report));
    const summary_path = try std.fs.path.join(allocator, &.{ report_dir, "summary.md" });
    var baseline: std.ArrayList(u8) = .empty;
    try baselineConsole(allocator, report, &baseline);
    const baseline_section = if (baseline.items.len == 0) "" else try std.fmt.allocPrint(allocator, "\n## Allocation baseline\n\n```\n{s}```\n", .{baseline.items});
    var diag_section: std.ArrayList(u8) = .empty;
    if (diag.exploration.missing_feedback) |why| try diag_section.print(allocator, "\nInconclusive (`no_coverage_feedback`): {s}.\n", .{why});
    if (diag.exploration.decode_rejected != 0 or diag.exploration.property_rejected != 0 or diag.exploration.model_outside != 0) {
        try diag_section.print(allocator, "\nRejection breakdown: decode={d}, property={d}, model_outside={d}.\n", .{ diag.exploration.decode_rejected, diag.exploration.property_rejected, diag.exploration.model_outside });
    }
    for (report.limits) |limit| try diag_section.print(allocator, "\nLimit: {s}.\n", .{limit});
    for (diag.examples) |ex| {
        if (ex.shown_mismatch) |drift| {
            if (drift.show_failed) {
                try diag_section.print(allocator, "\nWarning (`saved_example_drift`): `{s}` has `shown_sha256` `{s}`, but `show` failed.\n", .{ drift.example, drift.expected_sha256 });
            } else {
                try diag_section.print(allocator, "\nWarning (`saved_example_drift`): `{s}` rendered sha256 `{s}` != recorded `{s}`.\n", .{ drift.example, drift.actual_sha256, drift.expected_sha256 });
            }
        }
    }
    var failure_section: std.ArrayList(u8) = .empty;
    if (diag.failure) |failure| {
        if (!failure.listed) try failure_section.print(allocator, "\n## Why\n\n{s}\n", .{try markdownText(allocator, failure.reason)});
        for (failure.messages) |line| try failure_section.print(allocator, "\n    {s}\n", .{agent.cut(line, 1500)});
        if (failure.input_path) |input| try failure_section.print(allocator, "\nInput: `{s}`\n", .{input});
        if (failure.shown) |shown| {
            var doc = agent.Doc.init(allocator);
            doc.block("    ", shown, 40, 500);
            try failure_section.print(allocator, "\n{s}", .{doc.buf.items});
        }
        for (failure.next) |next| try failure_section.print(allocator, "\n{c}{s}:\n\n    {s}\n", .{ std.ascii.toUpper(next[0][0]), next[0][1..], next[1] });
    }
    const summary = try std.fmt.allocPrint(allocator, "# roc-star: {s}\n\nOutcome: **{s}**. Baseline: **{s}**.\n{s}\nDeclared examples: {d}. Exploration: **{s}**.\n\nAttempted: {d}; accepted: {d}; rejected: {d}.\n{s}{s}{s}", .{ report.target, report.outcome, report.baseline_status, failure_section.items, report.examples.len, report.exploration.status, report.exploration.attempted, report.exploration.accepted, report.exploration.rejected, diag_section.items, baseline_section, try goalSummary(allocator, report.goals) });
    try atomicWrite(allocator, summary_path, summary);
}

/// Send a saved input as a witness, and say whether it was sent. With
/// `expected`, only the input that digest names is sent.
fn emitSuiteWitness(allocator: Allocator, path: []const u8, expected: ?[32]u8) bool {
    const bytes = readFile(allocator, path, max_input_len) catch return false;
    if (expected) |digest| if (!std.mem.eql(u8, &(hashBytes(bytes) catch return false), &digest)) return false;
    suite_wire.emitRaw(.fuzz_witness, bytes);
    return true;
}

const SuiteWitnessPreview = struct {
    executable: []const u8,
    output: []const u8,
    log: []const u8,
    seen: std.AutoHashMapUnmanaged([32]u8, void) = .empty,

    fn prepare(allocator: Allocator, report_dir: []const u8) !SuiteWitnessPreview {
        return .{
            .executable = std.process.executablePathAlloc(io(), allocator) catch display_executable,
            .output = try std.fs.path.join(allocator, &.{ report_dir, "shown-witness.txt" }),
            .log = try std.fs.path.join(allocator, &.{ report_dir, "shown-witness.log" }),
        };
    }

    fn emit(preview: *SuiteWitnessPreview, allocator: Allocator, input: []const u8) ![]const u8 {
        const gpa = std.heap.c_allocator;
        const raw = try readFile(gpa, input, max_input_len);
        defer gpa.free(raw);
        const digest = try hashBytes(raw);
        const hex = try allocator.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
        const seen = try preview.seen.getOrPut(allocator, digest);
        if (seen.found_existing) return hex;
        suite_wire.emitRaw(.fuzz_witness, raw);
        const result = runChild(allocator, &.{ preview.executable, "__quality-worker", input, preview.output, "show" }, preview.log, 1000) catch return hex;
        if (!result.passed()) return hex;
        const shown = readFile(gpa, preview.output, 8 * 1024 * 1024) catch return hex;
        defer gpa.free(shown);
        if (shown.len != 0 and std.unicode.utf8ValidateSlice(shown)) {
            suite_wire.emit(.fuzz_witness_text, .{ .sha256 = hex, .shown_text = shown });
        }
        return hex;
    }
};

fn emitSuiteFrontier(allocator: Allocator, path: []const u8, preview: *SuiteWitnessPreview) !void {
    const bytes = try readFile(allocator, path, max_json_len);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{});
    const entries = parsed.object.get("entries") orelse return error.MissingFrontierEntries;
    for (entries.array.items) |entry| {
        const metric = entry.object.get("metric").?.string;
        const per_byte = entry.object.get("per_byte").?.bool;
        const name = if (per_byte) try std.fmt.allocPrint(allocator, "{s}-per-byte", .{metric}) else metric;
        const points = entry.object.get("worst_by_size").?.array.items;
        for (points) |point| {
            const input = point.object.get("input") orelse .null;
            var digest: ?[]const u8 = null;
            if (input == .string) digest = preview.emit(allocator, input.string) catch null;
            suite_wire.emit(.fuzz_frontier, .{
                .metric = name,
                .per_byte = per_byte,
                .per_byte_floor = entry.object.get("per_byte_floor") orelse std.json.Value{ .integer = 32 },
                .budget_limit = entry.object.get("budget_limit") orelse .null,
                .size_class_bytes = point.object.get("input_length").?,
                .typical_median = point.object.get("typical_median") orelse .null,
                .worst_value = point.object.get("cost").?,
                .input_sha256 = digest,
            });
        }
    }
}

fn highRejectionRate(exploration_report: ExplorationReport) bool {
    const exploring = !commandIs(exploration_report.status, "not_requested") and !commandIs(exploration_report.status, "skipped");
    return exploring and exploration_report.accepted > 0 and mostRejected(exploration_report.attempted, exploration_report.accepted);
}

const OutsideHotspot = struct { rule_index: usize, count: u64 };

fn topOutsideRule(diag: ExplorationDiagnostics) ?OutsideHotspot {
    var best_idx: usize = 0;
    var best_count: u64 = 0;
    for (diag.model_outside_rules, 0..) |count, i| {
        if (count > best_count) {
            best_count = count;
            best_idx = i;
        }
    }
    if (best_count == 0) return null;
    return .{ .rule_index = best_idx, .count = best_count };
}

fn explorationPlateau(report: Report, diag: ExplorationDiagnostics) bool {
    if (report.goals.unreached.len == 0 or diag.elapsed_ms == 0) return false;
    const exploring = !commandIs(report.exploration.status, "not_requested") and !commandIs(report.exploration.status, "skipped");
    if (!exploring) return false;
    const idle_ms = if (diag.last_new_edge_ms) |last| diag.elapsed_ms -| last else diag.elapsed_ms;
    return idle_ms * 2 > diag.elapsed_ms;
}

fn emitSuiteDiagnosticNotes(allocator: Allocator, report: Report, diag: ReportDiagnostics) void {
    if (commandIs(report.outcome, "inconclusive") and report.exploration.original_input_complete) if (report.exploration.termination) |ended| if (!ended.passed()) {
        // Not a finding: the recording keeps the input that was running.
        _ = emitSuiteWitness(allocator, report.exploration.original_input.?, null);
        suite_wire.emit(.worker_note, .{ .severity = "warning", .code = "campaign_stopped", .trust_level = "degraded", .message = std.fmt.allocPrint(allocator, "The input that was running is kept as a lead, and is not a finding: {s}", .{report.error_message orelse stopped_reason}) catch stopped_reason, .details = .{ .input_sha256 = report.exploration.original_input_sha256 } });
    };
    if (diag.exploration.missing_feedback) |why| suite_wire.emit(.worker_note, .{ .severity = "warning", .code = "no_coverage_feedback", .trust_level = "degraded", .message = why });
    for (diag.examples, 0..) |ex, idx| {
        const name = if (idx < report.examples.len) report.examples[idx].name else "example";
        if (ex.shown_mismatch) |drift| {
            const msg = if (drift.show_failed)
                std.fmt.allocPrint(allocator, "Saved example '{s}' has shown_sha256 {s}, but show failed.", .{ name, drift.expected_sha256 }) catch continue
            else
                std.fmt.allocPrint(allocator, "Saved example '{s}' rendered digest {s} mismatches recorded shown_sha256 {s}.", .{ name, drift.actual_sha256, drift.expected_sha256 }) catch continue;
            suite_wire.emit(.worker_note, .{ .severity = "caveat", .code = "saved_example_drift", .trust_level = "caveat", .message = msg, .details = .{ .example = name, .expected_sha256 = drift.expected_sha256, .actual_sha256 = drift.actual_sha256 } });
        }
        if (ex.reject_reason.isDecodeFailure()) {
            const msg = std.fmt.allocPrint(allocator, "Saved example '{s}' failed binary decoding ({s}).", .{ name, @tagName(ex.reject_reason) }) catch continue;
            suite_wire.emit(.worker_note, .{ .severity = "error", .code = "saved_example_decode_failed", .trust_level = "full", .message = msg, .details = .{ .example = name, .reject_reason = @tagName(ex.reject_reason) } });
        }
    }
    if (highRejectionRate(report.exploration)) {
        const msg = std.fmt.allocPrint(allocator, "Exploration rejected {d} of {d} inputs ({d} decode, {d} property).", .{ report.exploration.rejected, report.exploration.attempted, diag.exploration.decode_rejected, diag.exploration.property_rejected }) catch return;
        suite_wire.emit(.worker_note, .{ .severity = "caveat", .code = "high_rejection_rate", .trust_level = "caveat", .message = msg, .details = .{ .attempted = report.exploration.attempted, .accepted = report.exploration.accepted, .decode_rejected = diag.exploration.decode_rejected, .property_rejected = diag.exploration.property_rejected, .model_outside = diag.exploration.model_outside } });
    }
    if (diag.exploration.model_mode == 3 and report.exploration.attempted > 0 and diag.exploration.model_outside * 2 > report.exploration.attempted) {
        if (topOutsideRule(diag.exploration)) |hot| {
            const msg = std.fmt.allocPrint(allocator, "Model step_target rejected {d} of {d} inputs outside invariant domain (always rule #{d}: {d}).", .{ diag.exploration.model_outside, report.exploration.attempted, hot.rule_index, hot.count }) catch return;
            suite_wire.emit(.worker_note, .{ .severity = "caveat", .code = "model_outside_storm", .trust_level = "caveat", .message = msg, .details = .{ .top_rule_index = hot.rule_index, .top_rule_count = hot.count, .outside_rejects = diag.exploration.model_outside } });
        }
    }
    for (report.limits) |limit| suite_wire.emit(.worker_note, .{ .severity = "caveat", .code = "walk_events_beyond_byte", .trust_level = "caveat", .message = limit });
    if (explorationPlateau(report, diag.exploration)) {
        const msg = std.fmt.allocPrint(allocator, "Coverage plateaued ({d} ms elapsed; last new edge at {d} ms) with {d} unreached goal(s).", .{ diag.exploration.elapsed_ms, diag.exploration.last_new_edge_ms orelse 0, report.goals.unreached.len }) catch return;
        suite_wire.emit(.worker_note, .{ .severity = "info", .code = "coverage_plateau", .trust_level = "full", .message = msg });
    }
    if (diag.exploration.walk_snapshot) |snap| {
        const msg = std.fmt.allocPrint(allocator, "Recovered MSNP walk crash snapshot at phase={s}, depth={d}, event={s}.", .{ snap.phaseName(), snap.depth, snap.event }) catch return;
        suite_wire.emit(.worker_note, .{ .severity = "error", .code = "walk_crash_recovered", .trust_level = "full", .message = msg, .details = .{ .phase = snap.phaseName(), .depth = snap.depth, .state = snap.state, .event = snap.event, .trace = snap.trace } });
    }
}

/// Tell the supervisor of a suite why this target failed, on one line of its log.
fn sayWorkerFailure(allocator: Allocator, reason: []const u8) void {
    const line = std.fmt.allocPrint(allocator, "{s}{s}\n", .{ verdicts.worker_mark, reason }) catch return;
    std.mem.replaceScalar(u8, line[0 .. line.len - 1], '\n', ' ');
    writeFd(2, line);
}

fn saveReport(allocator: Allocator, report: Report, report_dir: []const u8) !void {
    return saveReportWith(allocator, report, report_dir, .{});
}

fn saveReportWith(allocator: Allocator, given: Report, report_dir: []const u8, evidence_diag: ReportDiagnostics) !void {
    var diag = evidence_diag;
    var report = given;
    if (try walkLimit(allocator, diag)) |limit| report.limits = try allocator.dupe([]const u8, &.{limit});
    diag.failure = describeFailure(allocator, report, report_dir, !suite_wire.active()) catch null;
    if (suite_wire.active()) {
        if (diag.failure) |failure| sayWorkerFailure(allocator, failure.reason);
        var preview = try SuiteWitnessPreview.prepare(allocator, report_dir);
        for (report.examples) |example| _ = preview.emit(allocator, example.input_path) catch null;
        for (report.goals.inventory) |goal| {
            if (goal.first) |first| if (first.input_path) |path| {
                _ = preview.emit(allocator, path) catch null;
            };
        }
        if (report.exploration.finding_kind != null) if (report.exploration.original_input) |path| {
            _ = preview.emit(allocator, path) catch null;
        };
        if (report.exploration.worst_case_summary) |path| try emitSuiteFrontier(allocator, path, &preview);
        var report_json = try std.json.parseFromSliceLeaky(std.json.Value, allocator, try json(allocator, report), .{});
        var evidence: std.json.ObjectMap = .empty;
        for ([_][]const u8{ "trace", "breadcrumbs" }, [_]?[]const u8{ report.exploration.original_trace, report.exploration.breadcrumbs }) |key, path_opt| {
            const path = path_opt orelse continue;
            const bytes = readFile(allocator, path, max_json_len) catch continue;
            const data = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{}) catch continue;
            try evidence.put(allocator, key, data);
        }
        try report_json.object.put(allocator, "suite_finding_evidence", .{ .object = evidence });
        try report_json.object.put(allocator, "failure_messages", try failureMessages(allocator, report, report_dir));
        if (current_paired_target.len > 0) try report_json.object.put(allocator, "paired_target_name", .{ .string = current_paired_target });
        emitSuiteDiagnosticNotes(allocator, report, diag);
        suite_wire.emit(.fuzz_report, report_json);
        const status: u8 = if (commandIs(report.outcome, "passed"))
            (if (commandIs(report.baseline_status, "improved")) 5 else 0)
        else if (commandIs(report.outcome, "inconclusive"))
            1
        else if (commandIs(report.outcome, nothing_to_check))
            6
        else if (commandIs(report.outcome, "infrastructure_error"))
            3
        else
            2;
        suite_wire.emit(.verdict, status);
    }
    try writeReportFiles(allocator, report, report_dir, diag);
    if (!commandIs(report.command, "measure")) try printConsole(allocator, report, report_dir, diag);
}

fn printConsole(allocator: Allocator, report: Report, report_dir: []const u8, diag: ReportDiagnostics) !void {
    if (agent.enabled) return printAgentReport(allocator, report, report_dir, diag);
    try printResult(allocator, report, report_dir, diag);
    // A suite worker's stdout is its telemetry.
    if (!suite_wire.active()) try printVerdict(allocator, report, diag.failure);
}

// ---------------------------------------------------------------------------
// Agent output (see perf/agent.zig)

/// The absolute executable, to render inputs with, and the invocation's
/// arguments after the executable, to repeat.
var supervisor_executable: []const u8 = "";
var invocation: []const []const u8 = &.{};
var current_target: []const u8 = "";
var current_paired_target: []const u8 = "";
/// The baseline options of this invocation, which an `accept` it suggests
/// must repeat.
var baseline_option: ?[]const u8 = null;
var profile_option: []const u8 = "default";

/// The `accept` that acts on this invocation's baseline comparison.
fn acceptCommand(allocator: Allocator, target: []const u8, raise: bool, for_agent: bool) []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    parts.append(allocator, "accept") catch {};
    if (baseline_option) |path| parts.append(allocator, std.fmt.allocPrint(allocator, "--baseline={s}", .{path}) catch "") catch {};
    if (!commandIs(profile_option, "default")) parts.append(allocator, std.fmt.allocPrint(allocator, "--profile={s}", .{profile_option}) catch "") catch {};
    if (raise) parts.append(allocator, "--allow-increase") catch {};
    if (for_agent) parts.append(allocator, agent.flag) catch {};
    return agentCommand(allocator, target, parts.items);
}

/// `EXAMPLE: REGION STATISTIC OBSERVED, accepted CEILING`, or, for a ceiling
/// `accept` moved, `EXAMPLE: REGION STATISTIC OLD -> NEW`.
fn statisticChangeText(allocator: Allocator, change: StatisticChange, moved: bool) []const u8 {
    if (moved) return std.fmt.allocPrint(allocator, "{s}: {s} {s} {d} -> {d}", .{ change.example, change.region, change.statistic, change.accepted, change.observed }) catch "";
    return std.fmt.allocPrint(allocator, "{s}: {s} {s} {d}, accepted {d}", .{ change.example, change.region, change.statistic, change.observed, change.accepted }) catch "";
}

/// How many baseline values or examples the console lists; the report lists them all.
const printed_change_limit = 8;

fn printStatisticChanges(allocator: Allocator, message: *std.ArrayList(u8), changes: []const StatisticChange, moved: bool) !void {
    for (changes, 0..) |change, index| {
        if (index == printed_change_limit) {
            try message.print(allocator, "  and {d} more, listed in report.json\n", .{changes.len - index});
            break;
        }
        try message.print(allocator, "  {s}\n", .{statisticChangeText(allocator, change, moved)});
    }
}

fn printExampleChanges(allocator: Allocator, message: *std.ArrayList(u8), changes: []const ExampleChange) !void {
    for (changes, 0..) |change, index| {
        if (index == printed_change_limit) {
            try message.print(allocator, "  and {d} more, listed in report.json\n", .{changes.len - index});
            break;
        }
        try message.print(allocator, "  {s}: {s}\n", .{ change.example, change.detail });
    }
}

fn plural(count: usize, one: []const u8, many: []const u8) []const u8 {
    return if (count == 1) one else many;
}

/// The console lines for the allocation baseline: what moved, and what to run.
fn baselineConsole(allocator: Allocator, report: Report, message: *std.ArrayList(u8)) !void {
    const comparison = report.baseline_comparison;
    const exceeded = comparison.exceeded;
    const improved = comparison.improved;
    const changed = comparison.changed_examples;
    if (commandIs(report.command, "accept")) {
        if (commandIs(report.baseline_status, "exceeded")) {
            try message.print(allocator, "accept refused: {d} {s} would rise above the baseline; nothing was written:\n", .{ exceeded.len, plural(exceeded.len, "value", "values") });
            try printStatisticChanges(allocator, message, exceeded, false);
            try message.print(allocator, "To raise them, if the increase is intended: {s}\n", .{comparison.next_command orelse ""});
            return;
        }
        if (!commandIs(report.baseline_status, "accepted")) return;
        if (improved.len != 0) try message.print(allocator, "Tightened {d} {s}:\n", .{ improved.len, plural(improved.len, "value", "values") });
        try printStatisticChanges(allocator, message, improved, true);
        if (exceeded.len != 0) try message.print(allocator, "Raised {d} {s} (--allow-increase):\n", .{ exceeded.len, plural(exceeded.len, "value", "values") });
        try printStatisticChanges(allocator, message, exceeded, true);
        if (changed.len != 0) try message.print(allocator, "Recorded ceilings for {d} {s}:\n", .{ changed.len, plural(changed.len, "example", "examples") });
        try printExampleChanges(allocator, message, changed);
        return;
    }
    if (exceeded.len != 0) {
        try message.print(allocator, "Above the baseline ({d} {s}):\n", .{ exceeded.len, plural(exceeded.len, "value", "values") });
        try printStatisticChanges(allocator, message, exceeded, false);
    }
    if (changed.len != 0) {
        try message.print(allocator, "Needs acceptance ({d} {s}; the accepted ceilings describe another input or other regions):\n", .{ changed.len, plural(changed.len, "example", "examples") });
        try printExampleChanges(allocator, message, changed);
    }
    if (improved.len != 0) {
        try message.print(allocator, "Below the baseline ({d} {s}; this does not fail the run):\n", .{ improved.len, plural(improved.len, "value", "values") });
        try printStatisticChanges(allocator, message, improved, false);
    }
    const next = comparison.next_command orelse return;
    if (exceeded.len != 0) {
        try message.print(allocator, "If the increase is intended, raise the baseline: {s}\n", .{next});
    } else if (changed.len != 0) {
        try message.print(allocator, "Record ceilings for them: {s}\n", .{next});
    } else if (improved.len != 0) {
        try message.print(allocator, "Tighten the baseline: {s}\n", .{next});
    }
}

/// `EXE [--target=NAME] PART...` for the shell this was started from.
pub fn agentCommand(allocator: Allocator, target: []const u8, parts: []const []const u8) []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(allocator, display_executable) catch {};
    if (selector_needed) argv.append(allocator, commands.targetOption(allocator, target)) catch {};
    argv.appendSlice(allocator, parts) catch {};
    return commands.line(allocator, argv.items);
}

/// This invocation again, in agent mode.
fn rerunCommand(allocator: Allocator, target: []const u8) []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (invocation) |arg| {
        if (std.mem.startsWith(u8, arg, "--report-dir=")) continue;
        parts.append(allocator, arg) catch {};
    }
    for (performance_arguments) |arg| if (!std.mem.startsWith(u8, arg, "--progress-fd=")) parts.append(allocator, arg) catch {};
    parts.append(allocator, agent.flag) catch {};
    return agentCommand(allocator, target, parts.items);
}

/// The command-line budgets, which a replay must repeat to fail the same way.
fn budgetArguments(allocator: Allocator) []const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (performance_arguments) |arg| {
        if (std.mem.startsWith(u8, arg, "--max-") and !std.mem.startsWith(u8, arg, "--max-growth=")) parts.append(allocator, arg) catch {};
        if (std.mem.startsWith(u8, arg, "--per-byte-floor=")) parts.append(allocator, arg) catch {};
    }
    return parts.items;
}

/// The arguments that replay `path` as `report` ran it: its budgets and the
/// limits that were not the usual ones.
fn replayArguments(allocator: Allocator, report: Report, path: []const u8) []const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    parts.appendSlice(allocator, &.{ "replay", path }) catch {};
    parts.appendSlice(allocator, budgetArguments(allocator)) catch {};
    parts.appendSlice(allocator, timeArguments(allocator, report)) catch {};
    const used: ?u64 = if (memoryUsed(report)) default_memory_limit else null;
    if (recorded_memory_limit orelse used) |limit| parts.append(allocator, std.fmt.allocPrint(allocator, "--memory-limit={d}", .{limit}) catch return parts.items) catch {};
    if (!report.configuration.leak_detection) parts.append(allocator, "--no-detect-leaks") catch {};
    return parts.items;
}

fn timeArguments(allocator: Allocator, report: Report) []const []const u8 {
    const limit = report.configuration.invocation_deadline_ms;
    if (limit == 10_000) return &.{};
    return allocator.dupe([]const u8, &.{std.fmt.allocPrint(allocator, "--timeout={d}", .{limit / 1000}) catch return &.{}}) catch &.{};
}

/// The limit asked for on the command line.
var recorded_memory_limit: ?u64 = null;

/// Whether a replay needs a campaign's own memory limit to fail again.
fn memoryUsed(report: Report) bool {
    return report.exploration.finding_kind != null and commandIs(report.exploration.finding_kind.?, "oom");
}

fn concat(allocator: Allocator, a: []const []const u8, b: []const []const u8) []const []const u8 {
    const out = allocator.alloc([]const u8, a.len + b.len) catch return a;
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len..], b);
    return out;
}

/// What a child's span of the campaign log says about how it ended.
const LogFacts = struct {
    /// Failure lines (crash and assertion messages, budget and leak
    /// reports, libFuzzer errors), first seen first.
    messages: []const []const u8 = &.{},
    /// Where libFuzzer saved the failing input.
    witness: ?[]const u8 = null,
    /// The last lines, when nothing else explains the end.
    tail: []const []const u8 = &.{},
    /// The platform check that failed, as the platform names it, without the
    /// values it failed on.
    check: ?[]const u8 = null,
};

/// What the host writes before a crash that a check of the platform made.
pub const failed_check_mark = "[roc-star failed check] ";

/// The failure lines of each example that failed, by name, and of exploration
/// under "", for the suite's recording.
fn failureMessages(allocator: Allocator, report: Report, report_dir: []const u8) !std.json.Value {
    const log_path = try std.fs.path.join(allocator, &.{ report_dir, "run.log" });
    var by_input: std.json.ObjectMap = .empty;
    for (report.examples) |example| if (example.finding_kind != null) try by_input.put(allocator, example.name, try messageList(allocator, log_path, example.log));
    if (report.exploration.finding_kind != null) if (report.exploration.log) |span| try by_input.put(allocator, "", try messageList(allocator, log_path, span));
    return .{ .object = by_input };
}

fn messageList(allocator: Allocator, log_path: []const u8, span: LogSpan) !std.json.Value {
    var list = std.json.Array.init(allocator);
    for (logFacts(allocator, log_path, span).messages) |message| try list.append(.{ .string = message });
    return .{ .array = list };
}

/// The line without libFuzzer's process id, if the host or libFuzzer wrote it
/// about a failure.
fn failureLine(line: []const u8) ?[]const u8 {
    if (engineLine(line)) |said| return if (std.mem.startsWith(u8, said, "ERROR: libFuzzer")) said else null;
    for (host_signs) |sign| if (std.mem.startsWith(u8, line, sign[0])) return line;
    for ([_][]const u8{ "[roc-star crash probe]", "roc-star: ", "ALARM: working on the last Unit" }) |mark| if (std.mem.startsWith(u8, line, mark)) return line;
    return null;
}

fn logFacts(allocator: Allocator, path: []const u8, span: LogSpan) LogFacts {
    const limit: u64 = 1024 * 1024;
    const start = span.offset + (span.length -| limit);
    const length: usize = @intCast(@min(span.length, limit));
    const path_z = allocator.dupeSentinel(u8, path, 0) catch return .{};
    const file = native.fopen(path_z.ptr, "rb") orelse return .{};
    defer _ = std.c.fclose(file);
    const bytes = allocator.alloc(u8, length) catch return .{};
    const got = native.pread(fileno(file), bytes.ptr, length, @intCast(start));
    if (got <= 0) return .{};
    const text = bytes[0..@intCast(got)];
    var messages: std.ArrayList([]const u8) = .empty;
    var witness: ?[]const u8 = null;
    var check: ?[]const u8 = null;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        lines.append(allocator, line) catch {};
        if (std.mem.startsWith(u8, line, "artifact_prefix=")) if (std.mem.indexOf(u8, line, "Test unit written to ")) |at| {
            witness = line[at + "Test unit written to ".len ..];
        };
        if (valueAfter(line, failed_check_mark)) |name| check = name;
        const message = failureLine(line) orelse continue;
        const seen = for (messages.items) |m| {
            if (std.mem.eql(u8, m, message)) break true;
        } else false;
        if (!seen and messages.items.len < 6) messages.append(allocator, message) catch {};
    }
    const tail_from = lines.items.len -| 5;
    return .{ .messages = messages.items, .witness = witness, .tail = lines.items[tail_from..], .check = check };
}

/// The target's `show` of an input, rendered by a fresh worker with its own
/// temporary log, so the report directory gains no file.
fn renderShown(allocator: Allocator, input_path: []const u8) ?[]const u8 {
    if (supervisor_executable.len == 0) return null;
    const directory = if (native.windows) blk: {
        var tmp_buf: [1024]u8 = undefined;
        const n = native.star_temp_dir(&tmp_buf, tmp_buf.len);
        const base = if (n > 0) tmp_buf[0..@intCast(n)] else ".";
        break :blk std.fmt.allocPrintSentinel(allocator, "{s}\\roc-star-agent-XXXXXX", .{base}, 0) catch return null;
    } else std.fmt.allocPrintSentinel(allocator, "/tmp/roc-star-agent-XXXXXX", .{}, 0) catch return null;
    if (mkdtemp(directory.ptr) == null) return null;
    defer std.Io.Dir.cwd().deleteTree(io(), directory) catch {};
    const shown_path = std.fs.path.join(allocator, &.{ directory, "shown.txt" }) catch return null;
    const log_path = std.fs.path.join(allocator, &.{ directory, "show.log" }) catch return null;
    const argv = [_][]const u8{ supervisor_executable, "__quality-worker", input_path, shown_path, "show" };
    const result = runChild(allocator, &argv, log_path, 10_000) catch return null;
    if (!result.passed()) return null;
    return readFile(allocator, shown_path, max_json_len) catch null;
}

fn agentMessages(doc: *agent.Doc, facts: LogFacts) void {
    if (facts.messages.len == 0) {
        if (facts.tail.len == 0) return;
        doc.raw("- last log lines:\n");
        for (facts.tail) |line| doc.block("    ", line, 1, 300);
        return;
    }
    for (facts.messages) |message| {
        doc.raw("- message: ");
        doc.block("", message, 1, 1500);
    }
}

fn agentInput(doc: *agent.Doc, allocator: Allocator, label: []const u8, path: []const u8) void {
    const bytes = readFile(allocator, path, max_recording_len) catch {
        doc.p("- {s}: `{s}` (unreadable)\n", .{ label, path });
        return;
    };
    doc.p("- {s}: `{s}` ({d} bytes)\n", .{ label, path, bytes.len });
    if (renderShown(allocator, path)) |shown| {
        doc.raw("- shown input:\n");
        doc.block("    ", shown, 12, 300);
    }
}

fn jsonFloat(value: ?std.json.Value) ?f64 {
    return switch (value orelse return null) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

/// One finding per metric of a worst-case search (`--maximize`), from its
/// `summary.json`. Returns the last finding number used.
fn agentWorstCases(doc: *agent.Doc, allocator: Allocator, target: []const u8, path: []const u8, first: usize) usize {
    var number = first;
    const bytes = readFile(allocator, path, max_json_len) catch return number;
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{}) catch return number;
    const entries = if (value == .object) value.object.get("entries") orelse return number else return number;
    if (entries != .array) return number;
    for (entries.array.items) |entry| {
        if (entry != .object) continue;
        const metric = if (entry.object.get("metric")) |m| (if (m == .string) m.string else "?") else "?";
        const per_byte = if (entry.object.get("per_byte")) |p| p == .bool and p.bool else false;
        const input = if (entry.object.get("input")) |i| (if (i == .string) i.string else "") else "";
        number += 1;
        doc.p("### {d}. worst-case search: {s}{s}\n", .{ number, metric, if (per_byte) " per byte" else "" });
        doc.p("- worst: {s} {s}{s} for a {d:.0}-byte input", .{ agent.fmtCount(allocator, jsonFloat(entry.object.get("worst")) orelse 0), metric, if (per_byte) " per byte" else "", jsonFloat(entry.object.get("input_length")) orelse 0 });
        if (jsonFloat(entry.object.get("worst_over_median"))) |ratio| doc.p(", {d:.1}x the median input", .{ratio});
        doc.p("; witness `{s}`\n", .{input});
        if (entry.object.get("worst_case_exponent")) |fit| if (fit == .object) {
            doc.p("- the worst input of each size grows as size^{d:.2} (r2 {d:.2}, {d:.0} size classes)\n", .{ jsonFloat(fit.object.get("exponent")) orelse 0, jsonFloat(fit.object.get("r2")) orelse 0, jsonFloat(fit.object.get("points")) orelse 0 });
        };
        if (jsonFloat(entry.object.get("growth_claim"))) |claim| {
            const holds = entry.object.get("growth_claim_holds") orelse .null;
            doc.p("- growth claim size^{d:.2}: {s}\n", .{ claim, if (holds != .bool) "not judged" else if (holds.bool) "holds" else "FAILS" });
        }
        if (input.len != 0) {
            doc.p("- find where the cost is: `{s}`\n", .{agentCommand(allocator, target, &.{ "profile", input, agent.flag })});
            const keep = std.fmt.allocPrint(allocator, "--keep-cost={s}{s}:90", .{ metric, if (per_byte) "-per-byte" else "" }) catch "--keep-cost=instructions:90";
            doc.p("- shrink it keeping the cost: `{s}`\n", .{agentCommand(allocator, target, &.{ "minimize", input, minimizedPath(allocator, input), keep, agent.flag })});
        }
    }
    doc.p("- search summary: `{s}`\n", .{path});
    return number;
}

fn outcomeExit(outcome: []const u8) u8 {
    if (commandIs(outcome, "passed")) return 0;
    if (commandIs(outcome, nothing_to_check)) return verdicts.nothing_exit;
    if (wasInterrupted() and (commandIs(outcome, "inconclusive") or commandIs(outcome, "infrastructure_error"))) return interrupted_exit;
    if (commandIs(outcome, "infrastructure_error")) return 2;
    return 1;
}

fn joinNames(allocator: Allocator, names: []const []const u8, limit: usize) []const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (names, 0..) |name, i| {
        if (i == limit) {
            text.print(allocator, ", and {d} more", .{names.len - limit}) catch {};
            break;
        }
        text.print(allocator, "{s}{s}", .{ if (i == 0) "" else ", ", name }) catch {};
    }
    return text.items;
}

fn agentStatisticChanges(doc: *agent.Doc, indent: []const u8, changes: []const StatisticChange, moved: bool) void {
    for (changes, 0..) |change, index| {
        if (index == 20) {
            doc.p("{s}- and {d} more: `baseline_comparison` in the report\n", .{ indent, changes.len - index });
            break;
        }
        if (moved) {
            doc.p("{s}- `{s}`, region `{s}`: {s} {d} -> {d}\n", .{ indent, change.example, change.region, change.statistic, change.accepted, change.observed });
        } else doc.p("{s}- `{s}`, region `{s}`: {s} {d}, accepted {d}\n", .{ indent, change.example, change.region, change.statistic, change.observed, change.accepted });
    }
}

/// The allocation baseline's findings: values above their ceilings, values
/// an `accept --allow-increase` raised, and examples recorded afresh or
/// needing it. Returns the last finding number used.
fn agentBaseline(doc: *agent.Doc, allocator: Allocator, report: Report, first: usize) usize {
    var number = first;
    const comparison = report.baseline_comparison;
    const target = report.target;
    const accepting = commandIs(report.command, "accept");
    const accepted = commandIs(report.baseline_status, "accepted");
    if (comparison.exceeded.len != 0 and (accepted or commandIs(report.baseline_status, "exceeded"))) {
        number += 1;
        if (accepted) {
            doc.p("### {d}. raised {d} accepted allocation {s} (--allow-increase)\n", .{ number, comparison.exceeded.len, plural(comparison.exceeded.len, "value", "values") });
        } else doc.p("### {d}. allocations above the baseline ({d} {s})\n", .{ number, comparison.exceeded.len, plural(comparison.exceeded.len, "value", "values") });
        agentStatisticChanges(doc, "", comparison.exceeded, accepted);
        if (!accepted) {
            doc.p("- baseline: `{s}`; observations: `examples[].observations` in the report\n", .{report.baseline_path});
            for (report.examples) |example| if (commandIs(example.name, comparison.exceeded[0].example)) {
                doc.p("- see where `{s}` allocates: `{s}`\n", .{ example.name, agentCommand(allocator, target, &.{ "profile", example.input_path, agent.flag }) });
                break;
            };
            doc.p("- {s}if the increase is intended, raise the ceilings: `{s}`\n", .{ if (accepting) "nothing was written; " else "", acceptCommand(allocator, target, true, true) });
        }
    }
    if (comparison.changed_examples.len != 0 and (accepted or commandIs(report.baseline_status, "changed") or commandIs(report.baseline_status, "exceeded"))) {
        number += 1;
        const count = comparison.changed_examples.len;
        if (accepted) {
            doc.p("### {d}. recorded ceilings for {d} {s}\n", .{ number, count, plural(count, "example", "examples") });
        } else doc.p("### {d}. allocation baseline needs acceptance ({d} {s})\n", .{ number, count, plural(count, "example", "examples") });
        for (comparison.changed_examples, 0..) |change, index| {
            if (index == 20) {
                doc.p("- and {d} more: `baseline_comparison` in the report\n", .{count - index});
                break;
            }
            doc.p("- `{s}`: {s}\n", .{ change.example, change.detail });
        }
        if (!accepted) {
            doc.raw("- the accepted ceilings describe another input or other regions, so they are not compared\n");
            if (comparison.exceeded.len == 0) doc.p("- record ceilings for them: `{s}`\n", .{acceptCommand(allocator, target, false, true)});
        }
    }
    return number;
}

fn agentTraceRules(doc: *agent.Doc, trace_val: ?std.json.Value) void {
    const trace = trace_val orelse return;
    if (trace != .object) return;
    const regions = if (trace.object.get("regions")) |r| (if (r == .array) r.array.items else &.{}) else &.{};
    if (trace.object.get("rules")) |rules| if (rules == .array) {
        var printed: usize = 0;
        for (rules.array.items) |rule| {
            if (rule != .object) continue;
            const passed = rule.object.get("passed") orelse continue;
            if (passed == .bool and passed.bool) continue;
            const kind = if (rule.object.get("kind")) |k| (if (k == .string) k.string else "?") else "?";
            const a = if (rule.object.get("a")) |v| (if (v == .string) v.string else "") else "";
            const b = if (rule.object.get("b")) |v| (if (v == .string) v.string else "") else "";
            const expected = unsignedField(rule, "expected");
            const obs_a = unsignedField(rule, "observed_a") orelse 0;
            const obs_b = unsignedField(rule, "observed_b") orelse 0;
            var scope_name: []const u8 = "$property";
            if (unsignedField(rule, "scope_id")) |sid| {
                if (sid > 0 and sid <= regions.len and regions[@intCast(sid - 1)] == .object) {
                    if (regions[@intCast(sid - 1)].object.get("name")) |n| if (n == .string) {
                        scope_name = n.string;
                    };
                }
            }
            if (expected) |exp| {
                doc.p("- failed trace rule ({s}) in `{s}`: `{s}` expected {d}, observed {d}\n", .{ kind, scope_name, a, exp, obs_a });
            } else if (b.len > 0) {
                doc.p("- failed trace rule ({s}) in `{s}`: `{s}` ({d}) before `{s}` ({d})\n", .{ kind, scope_name, a, obs_a, b, obs_b });
            } else {
                doc.p("- failed trace rule ({s}) in `{s}`: `{s}` observed {d}\n", .{ kind, scope_name, a, obs_a });
            }
            printed += 1;
            if (printed >= 6) break;
        }
    };
    if (trace.object.get("events")) |events| if (events == .array and events.array.items.len > 0) {
        const items = events.array.items;
        const limit = @min(items.len, 12);
        doc.raw("- trace events: ");
        for (items[0..limit], 0..) |ev, i| {
            if (ev != .object) continue;
            const ek = if (ev.object.get("kind")) |k| (if (k == .string) k.string else "") else "";
            const en = if (ev.object.get("name")) |n| (if (n == .string) n.string else "") else "";
            doc.p("{s}{s}:{s}", .{ if (i == 0) "" else " -> ", ek, en });
        }
        if (items.len > limit) doc.p(" ... ({d} more)", .{items.len - limit});
        doc.raw("\n");
    };
}

fn agentBreadcrumbsText(doc: *agent.Doc, text: []const u8, complete: bool) void {
    if (text.len == 0) return;
    doc.p("- breadcrumbs{s}:\n", .{if (complete) "" else " (truncated/incomplete)"});
    doc.block("    ", text, 8, 240);
}

fn agentWalkSnapshot(doc: *agent.Doc, snap: ModelSnapshot) void {
    doc.p("- walk crash snapshot (phase `{s}`, depth {d}):\n", .{ snap.phaseName(), snap.depth });
    if (snap.event.len > 0) doc.p("  - crashing event: `{s}`\n", .{snap.event});
    if (snap.state.len > 0) {
        doc.raw("  - last state:\n");
        doc.block("    ", snap.state, 6, 240);
    }
    if (snap.trace.len > 0) {
        doc.raw("  - step prefix trace:\n");
        doc.block("    ", snap.trace, 16, 240);
    }
}

fn printAgentReport(allocator: Allocator, report: Report, report_dir: []const u8, diag: ReportDiagnostics) !void {
    const rendered = try formatAgentReport(allocator, report, report_dir, diag);
    writeFd(1, rendered);
}

fn formatAgentReport(allocator: Allocator, report: Report, report_dir: []const u8, diag: ReportDiagnostics) ![]const u8 {
    var doc = agent.Doc.init(allocator);
    const target = report.target;
    const exit = outcomeExit(report.outcome);
    const single_input = commandIs(report.command, "replay");
    const exploring = !commandIs(report.exploration.status, "not_requested") and !commandIs(report.exploration.status, "skipped");
    const log_path = try std.fs.path.join(allocator, &.{ report_dir, "run.log" });

    // The findings, counted first so the verdict can name the first.
    var failed_examples: std.ArrayList(usize) = .empty;
    var unjudged: ?ExampleReport = null;
    for (report.examples, 0..) |example, i| {
        if (example.finding_kind != null or commandIs(example.outcome, "rejected")) {
            try failed_examples.append(allocator, i);
        } else if (unjudged == null and !commandIs(example.outcome, "passed")) unjudged = example;
    }
    const exploration_finding = commandIs(report.exploration.status, "finding");

    var drift_count: usize = 0;
    for (diag.examples) |ex| if (ex.shown_mismatch != null) {
        drift_count += 1;
    };
    const high_reject = highRejectionRate(report.exploration);
    const outside_storm = diag.exploration.model_mode == 3 and report.exploration.attempted > 0 and diag.exploration.model_outside * 2 > report.exploration.attempted;

    doc.p("# roc-star {s}: {s}\n", .{ report.command, target });
    doc.p("verdict: {s} (exit {d})", .{ report.outcome, exit });
    if (commandIs(report.outcome, "passed")) {
        if (single_input) {
            doc.raw(": the input passed");
        } else if (commandIs(report.command, "accept")) {
            const comparison = report.baseline_comparison;
            doc.p(": accepted the observations of {d} examples as the baseline: tightened {d} {s}, raised {d}, recorded ceilings for {d} {s}", .{ report.examples.len, comparison.improved.len, plural(comparison.improved.len, "value", "values"), comparison.exceeded.len, comparison.changed_examples.len, plural(comparison.changed_examples.len, "example", "examples") });
        } else {
            if (report.examples.len != 0) doc.p(": {d} example{s} passed", .{ report.examples.len, if (report.examples.len == 1) "" else "s" });
            if (commandIs(report.baseline_status, "matched")) doc.raw(", at the allocation baseline");
            if (commandIs(report.baseline_status, "improved")) doc.p(", {d} allocation {s} below the baseline", .{ report.baseline_comparison.improved.len, plural(report.baseline_comparison.improved.len, "value", "values") });
            if (exploring) doc.p("{s}exploration ran {d} inputs ({d} kept) without a finding", .{ if (report.examples.len != 0) "; " else ": ", report.exploration.attempted, report.exploration.accepted });
        }
    } else if (failed_examples.items.len > 0) {
        const first = report.examples[failed_examples.items[0]];
        if (single_input) {
            doc.p(": the input failed ({s})", .{first.finding_kind orelse first.outcome});
        } else doc.p(": {d} of {d} examples failed, first {s} ({s})", .{ failed_examples.items.len, report.examples.len, first.name, first.finding_kind orelse first.outcome });
    } else if (exploration_finding) {
        doc.p(": exploration found a failing input ({s})", .{report.exploration.finding_kind orelse "unknown"});
    } else if (commandIs(report.baseline_status, "exceeded")) {
        const exceeded = report.baseline_comparison.exceeded;
        const refused = commandIs(report.command, "accept");
        doc.p(": {s}{d} allocation {s} {s} the baseline, such as {s}", .{ if (refused) "accept refused and wrote nothing; " else "", exceeded.len, plural(exceeded.len, "value", "values"), if (refused) "would rise above" else "above", statisticChangeText(allocator, exceeded[0], false) });
    } else if (commandIs(report.outcome, "baseline_changed")) {
        const changed = report.baseline_comparison.changed_examples;
        doc.p(": {d} example{s} need{s} acceptance: the accepted ceilings describe another input or other regions", .{ changed.len, if (changed.len == 1) "" else "s", if (changed.len == 1) "s" else "" });
    } else if (commandIs(report.outcome, "inconclusive")) {
        if (report.error_message) |message| {
            doc.p(": {s}", .{message});
        } else if (exploring and report.exploration.accepted == 0) {
            doc.raw(": exploration kept no input, so nothing was tested");
        } else doc.p(": no rule broke, but {d} of {d} goals were never reached", .{ report.goals.unreached.len, report.goals.declared });
    } else if (commandIs(report.outcome, nothing_to_check)) {
        doc.p(": {s}: {s}", .{ emptyOf(report).text(), report.error_message.? });
    } else if (report.error_message) |message| {
        doc.p(": {s}", .{message});
    }
    doc.raw("\n");
    if (!commandIs(report.outcome, nothing_to_check)) doc.raw(try verdicts.formatUnchecked(allocator, report.nothing_to_check));
    if (diag.exploration.missing_feedback != null) {
        doc.raw("trust: degraded (no_coverage_feedback)\n");
    } else if (drift_count > 0 or high_reject or outside_storm or report.limits.len != 0 or !report.exploration.breadcrumb_complete) {
        doc.raw("trust: caveat (");
        var first_cav = true;
        if (drift_count > 0) {
            doc.raw("saved_example_drift");
            first_cav = false;
        }
        if (high_reject) {
            doc.p("{s}high_rejection_rate", .{if (first_cav) "" else ","});
            first_cav = false;
        }
        if (outside_storm) {
            doc.p("{s}model_outside_storm", .{if (first_cav) "" else ","});
            first_cav = false;
        }
        if (report.limits.len != 0) {
            doc.p("{s}walk_events_beyond_byte", .{if (first_cav) "" else ","});
            first_cav = false;
        }
        if (!report.exploration.breadcrumb_complete) doc.p("{s}incomplete_breadcrumbs", .{if (first_cav) "" else ","});
        doc.raw(")\n");
    } else if (commandIs(report.outcome, "infrastructure_error")) {
        doc.raw("trust: degraded (infrastructure_error)\n");
    } else if (commandIs(report.outcome, nothing_to_check)) {
        doc.raw("trust: none (nothing_to_check)\n");
    } else {
        doc.raw("trust: full\n");
    }

    if (!single_input) {
        doc.p("campaign: {d} example{s}; baseline {s}; exploration {s}", .{ report.examples.len, if (report.examples.len == 1) "" else "s", report.baseline_status, report.exploration.status });
        if (exploring) {
            if (diag.exploration.model_outside > 0) {
                doc.p(" ({d} inputs: {d} kept, {d} rejected [decode {d}, property {d}, model_outside {d}])", .{ report.exploration.attempted, report.exploration.accepted, report.exploration.rejected, diag.exploration.decode_rejected, diag.exploration.property_rejected, diag.exploration.model_outside });
            } else {
                doc.p(" ({d} inputs: {d} kept, {d} rejected [decode {d}, property {d}])", .{ report.exploration.attempted, report.exploration.accepted, report.exploration.rejected, diag.exploration.decode_rejected, diag.exploration.property_rejected });
            }
        }
        if (report.goals.declared != 0) doc.p("; goals reached {d} of {d}", .{ report.goals.reached, report.goals.declared });
        doc.raw("\n");
    } else if (report.goals.declared != 0) {
        const reached = if (report.examples.len == 1) report.examples[0].goals_reached orelse &.{} else &.{};
        doc.p("goals this input reached: {d} of {d}{s}{s}\n", .{ reached.len, report.goals.declared, if (reached.len == 0) "" else ": ", joinNames(allocator, reached, 12) });
    }

    doc.section("Findings");
    var number: usize = 0;
    for (failed_examples.items) |index| {
        const example = report.examples[index];
        const ex_diag = if (index < diag.examples.len) diag.examples[index] else ExampleDiagnostics{};
        number += 1;
        const is_decode = ex_diag.reject_reason.isDecodeFailure();
        if (single_input) {
            if (is_decode) {
                doc.p("### {d}. [artifact_or_environment_drift] input: decode_failed ({s})", .{ number, @tagName(ex_diag.reject_reason) });
            } else doc.p("### {d}. input: {s}", .{ number, example.outcome });
        } else {
            if (is_decode) {
                doc.p("### {d}. [artifact_or_environment_drift] example {s}: decode_failed ({s})", .{ number, example.name, @tagName(ex_diag.reject_reason) });
            } else doc.p("### {d}. example {s}: {s}", .{ number, example.name, example.outcome });
        }
        if (example.finding_kind) |kind| doc.p(" ({s})", .{kind});
        doc.raw("\n");
        agentMessages(&doc, logFacts(allocator, log_path, example.log));
        if (is_decode) {
            doc.p("- binary decode failed ({s}) before running the property; re-encode or regenerate the saved witness (`{s}`)\n", .{ @tagName(ex_diag.reject_reason), agentCommand(allocator, target, &.{ "retain", example.input_path, retainedName(allocator, example.input_path), "--output=.roc-star/retained" }) });
        } else if (example.undecided) |why| {
            doc.p("- {s}\n", .{why});
        } else if (commandIs(example.outcome, "rejected")) {
            doc.raw("- the target rejected the input (`Fuzz.reject` or a nonzero outcome): an example must be kept\n");
        }
        if (example.trace_rules_passed == false or (example.finding_kind != null and commandIs(example.finding_kind.?, "trace_violation"))) {
            agentTraceRules(&doc, example.diagnostics);
        }
        if (ex_diag.walk_snapshot) |snap| {
            agentWalkSnapshot(&doc, snap);
        } else if (ex_diag.raw_breadcrumbs) |raw| {
            agentBreadcrumbsText(&doc, raw, true);
        }
        // A replay's input is the file it was given; the re-run repeats it.
        const input_path = if (single_input) example.name else example.input_path;
        if (number <= 3) agentInput(&doc, allocator, "input", input_path) else doc.p("- input: `{s}`\n", .{input_path});
        if (!single_input) doc.p("- reproduce: `{s}`\n", .{agentCommand(allocator, target, concat(allocator, replayArguments(allocator, report, example.input_path), &.{agent.flag}))});
        if (example.finding_kind != null and commandIs(example.finding_kind.?, "performance_budget")) doc.p("- find where the cost is: `{s}`\n", .{agentCommand(allocator, target, &.{ "profile", input_path, agent.flag })});
    }
    for (diag.examples) |ex_diag| {
        if (ex_diag.shown_mismatch) |drift| {
            number += 1;
            doc.p("### {d}. [artifact_or_environment_drift] saved example drift (`saved_example_drift`): {s}\n", .{ number, drift.example });
            if (drift.show_failed) {
                doc.p("- expected `shown_sha256` `{s}`, but `show` failed for `{s}`\n", .{ drift.expected_sha256, drift.example });
            } else {
                doc.p("- rendered `show` output SHA-256 `{s}` does not match declared `shown_sha256` `{s}` (possible silent generator/decoder layout drift)\n", .{ drift.actual_sha256, drift.expected_sha256 });
                if (drift.shown_text) |txt| {
                    doc.raw("- current rendered value:\n");
                    doc.block("    ", txt, 8, 240);
                }
            }
            doc.raw("- verify the decoded representative and update `shown_sha256` or migrate the saved witness\n");
        }
    }
    if (exploration_finding) {
        number += 1;
        const kind = report.exploration.finding_kind orelse "unknown";
        doc.p("### {d}. exploration: {s}\n", .{ number, kind });
        const span = report.exploration.log orelse LogSpan{};
        const facts = logFacts(allocator, log_path, span);
        agentMessages(&doc, facts);
        if (commandIs(kind, "trace_violation")) {
            if (report.exploration.original_trace) |trace_path| {
                if (readFile(allocator, trace_path, max_json_len)) |trace_bytes| {
                    if (std.json.parseFromSliceLeaky(std.json.Value, allocator, trace_bytes, .{ .allocate = .alloc_always })) |trace_val| {
                        agentTraceRules(&doc, trace_val);
                    } else |_| {}
                } else |_| {}
            }
        }
        if (diag.exploration.walk_snapshot) |snap| {
            agentWalkSnapshot(&doc, snap);
        } else if (diag.exploration.raw_breadcrumbs) |raw| {
            agentBreadcrumbsText(&doc, raw, report.exploration.breadcrumb_complete);
        } else if (report.exploration.breadcrumbs) |b_path| {
            if (readFile(allocator, b_path, max_json_len)) |raw| {
                agentBreadcrumbsText(&doc, raw, report.exploration.breadcrumb_complete);
            } else |_| {}
        }
        if (diag.exploration.model_mode == 3) {
            doc.raw("- `Model.step_target` failure disambiguation: confirm whether this violating pre-state is reachable from `init` via the paired `Model.explore_target`/`walk_target`; if reachable fix `step`, otherwise strengthen `Model.always` (or verify with `Model.prove_inductive`)\n");
        }
        const witness = facts.witness orelse report.exploration.original_input;
        if (witness) |path| {
            agentInput(&doc, allocator, "witness", path);
            if (facts.witness == null and !report.exploration.original_input_complete) doc.raw("- the saved input may be incomplete: the worker died while it was being recorded\n");
            const budgets = concat(allocator, budgetArguments(allocator), timeArguments(allocator, report));
            if (isGrowth(facts.messages)) {
                doc.p("- reproduce: many inputs broke this limit together, so no replay of one can; run the search again: `{s}`\n", .{rerunCommand(allocator, target)});
            } else {
                doc.p("- reproduce: `{s}`\n", .{agentCommand(allocator, target, concat(allocator, replayArguments(allocator, report, path), &.{agent.flag}))});
            }
            if (canMinimize(kind) and !isGrowth(facts.messages) and retainable(path)) doc.p("- minimize: `{s}`\n", .{agentCommand(allocator, target, concat(allocator, &.{ "minimize", path, minimizedPath(allocator, path) }, concat(allocator, budgets, &.{agent.flag})))});
            if (commandIs(kind, "performance_budget")) {
                doc.p("- measure its costs: `{s}`\n", .{agentCommand(allocator, target, &.{ "cost", path, agent.flag })});
                doc.p("- find where the cost is: `{s}`\n", .{agentCommand(allocator, target, &.{ "profile", path, agent.flag })});
            }
            if (retainable(path)) doc.p("- keep it as an example after the fix: `{s}` (prints a `Fuzz.saved` declaration)\n", .{agentCommand(allocator, target, &.{ "retain", path, retainedName(allocator, path), "--output=.roc-star/retained" })});
        } else doc.raw("- witness: not saved\n");
    }
    if (report.exploration.worst_case_summary) |summary| number = agentWorstCases(&doc, allocator, target, summary, number);
    number = agentBaseline(&doc, allocator, report, number);
    if (report.goals.unreached.len != 0 and !single_input) {
        number += 1;
        doc.p("### {d}. goals never reached ({d} of {d})\n", .{ number, report.goals.unreached.len, report.goals.declared });
        doc.p("- unreached: {s}\n", .{joinNames(allocator, report.goals.unreached, 20)});
        const candidates = collectGoalCandidates(allocator, report, diag);
        for (report.goals.unreached) |unreached| {
            if (suggestGoalTypo(unreached, candidates)) |typo| {
                doc.p("- possible typo for `{s}`: observed unmatched mark/region `{s}` (edit distance {d})\n", .{ unreached, typo.candidate, typo.distance });
            }
        }
        if (explorationPlateau(report, diag.exploration)) {
            doc.p("- coverage plateau: no new edges/features after {d} ms of {d} ms elapsed; increasing `--time=300` is unlikely to help — shape the generator, mint seeds with `Solve.mint_examples`, or add targeted `Fuzz.example` cases\n", .{ diag.exploration.last_new_edge_ms orelse 0, diag.exploration.elapsed_ms });
        } else {
            if (!report.goals.required) doc.raw("- not required here: they do not change the outcome\n");
            if (recorded_input) {
                doc.raw("- to reach them: check a recording of a run that reaches each one\n");
            } else doc.p("- to reach them: explore longer (`{s}`), or add an example whose input reaches each one\n", .{agentCommand(allocator, target, &.{ "run", "--time=300", agent.flag })});
        }
    }
    if (commandIs(report.outcome, "inconclusive") and exploring and report.exploration.attempted != 0 and (report.exploration.accepted == 0 or high_reject)) {
        number += 1;
        doc.p("### {d}. {s}\n", .{ number, if (high_reject) "too few inputs were kept" else "no input was kept" });
        const share = if (high_reject) "most" else "all";
        if (diag.exploration.model_mode == 3 and diag.exploration.model_outside > 0) {
            if (topOutsideRule(diag.exploration)) |hot| {
                doc.p("- `Model.step_target` rejected {s} of {d} inputs (`decode` {d}, `property` {d}, `model_outside` {d}); top rejecting `always` rule #{d} rejected {d} attempts — use a constructive generator or `Solve.mint_examples`\n", .{ share, report.exploration.attempted, diag.exploration.decode_rejected, diag.exploration.property_rejected, diag.exploration.model_outside, hot.rule_index, hot.count });
            } else {
                doc.p("- exploration ran {d} inputs and rejected {s} of them (`decode` {d}, `property` {d}, `model_outside` {d})\n", .{ report.exploration.attempted, share, diag.exploration.decode_rejected, diag.exploration.property_rejected, diag.exploration.model_outside });
            }
        } else if (diag.exploration.decode_rejected > diag.exploration.property_rejected) {
            doc.p("- exploration ran {d} inputs and rejected {s} of them mostly during decoding (`decode` {d}, `property` {d}); check `Binary` format/generator framing\n", .{ report.exploration.attempted, share, diag.exploration.decode_rejected, diag.exploration.property_rejected });
        } else {
            doc.p("- exploration ran {d} inputs and rejected {s} of them (`decode` {d}, `property` {d}); check what the generator produces and what the test rejects\n", .{ report.exploration.attempted, share, diag.exploration.decode_rejected, diag.exploration.property_rejected });
        }
    }
    if (commandIs(report.outcome, "inconclusive")) {
        const ended = report.exploration.termination;
        const lead: ?[]const u8 = if (unjudged) |example|
            (if (single_input) example.name else example.input_path)
        else if (ended != null and !ended.?.passed() and report.exploration.original_input_complete)
            report.exploration.original_input
        else
            null;
        if (lead) |path| {
            number += 1;
            doc.p("### {d}. stopped before it was judged\n", .{number});
            doc.raw("- no finding: the input that was running is only a lead\n");
            agentInput(&doc, allocator, "input", path);
            if (!single_input) doc.p("- run it on its own: `{s}`\n", .{agentCommand(allocator, target, concat(allocator, replayArguments(allocator, report, path), &.{agent.flag}))});
        }
    }
    if (commandIs(report.outcome, "infrastructure_error")) {
        number += 1;
        doc.p("### {d}. infrastructure error: {s}\n", .{ number, report.error_message orelse report.preparation.error_message orelse "unknown" });
        agentMessages(&doc, logFacts(allocator, log_path, (if (report.preparation.error_message != null) report.preparation.log else null) orelse LogSpan{ .offset = 0, .length = logSize(log_path) catch 0 }));
    }
    if (number == 0) doc.raw("none\n");

    doc.section("Limits");
    var limits: usize = 0;
    if (commandIs(report.outcome, "passed") and exploring) {
        doc.p("- exploration is evidence, not proof: {d} inputs found no failure\n", .{report.exploration.attempted});
        limits += 1;
    }
    if (commandIs(report.command, "check") and !commandIs(report.outcome, "infrastructure_error") and !commandIs(report.outcome, nothing_to_check)) {
        if (recorded_input) {
            doc.p("- check runs only the declared recordings; `{s}` checks the recordings a query makes from a database\n", .{agentCommand(allocator, target, &.{ "validate", "DB", "--query-file=QUERY.sql", agent.flag })});
        } else doc.p("- check runs only the declared examples; `{s}` searches beyond them\n", .{agentCommand(allocator, target, &.{ "explore", agent.flag })});
        limits += 1;
    }
    // Without an example there is nothing to accept.
    if (commandIs(report.baseline_status, "unbaselined") and report.examples.len != 0) {
        doc.p("- no allocation baseline for this host and profile, so allocation changes are not compared; `{s}` records one\n", .{acceptCommand(allocator, target, false, true)});
        limits += 1;
    }
    if (report.examples.len == 0 and !single_input and !commandIs(report.outcome, "infrastructure_error") and !commandIs(report.outcome, nothing_to_check)) {
        doc.raw(if (recorded_input) "- the target declares no recording\n" else "- the target declares no examples\n");
        limits += 1;
    }
    if (high_reject) {
        doc.p("- high rejection rate (`high_rejection_rate`): {d} of {d} exploration inputs were rejected (`decode` {d}, `property` {d}, `model_outside` {d})\n", .{ report.exploration.rejected, report.exploration.attempted, diag.exploration.decode_rejected, diag.exploration.property_rejected, diag.exploration.model_outside });
        limits += 1;
    }
    if (outside_storm) {
        if (topOutsideRule(diag.exploration)) |hot| {
            doc.p("- `Model.step_target` `Outside` rejection storm: `always` rule #{d} rejected {d} of {d} `Outside` attempts\n", .{ hot.rule_index, hot.count, diag.exploration.model_outside });
            limits += 1;
        }
    }
    for (report.limits) |limit| {
        doc.p("- {s}\n", .{limit});
        limits += 1;
    }
    if (!report.exploration.breadcrumb_complete) {
        doc.raw("- the breadcrumbs of the failing run are incomplete\n");
        limits += 1;
    }
    if (limits == 0) doc.raw("none\n");

    doc.section("Next commands");
    doc.command("rebuild after a change, to a new file", commands.rebuild(allocator, true, "APP.roc", display_executable));
    if (commandIs(report.outcome, nothing_to_check)) for (try nothingNext(allocator, report)) |next| doc.p("- {s}: `{s}`\n", .{ next[0], next[1] });
    if (commandIs(report.baseline_status, "improved")) {
        const improved = report.baseline_comparison.improved;
        doc.p("- tighten the allocation baseline to {d} lower {s}: `{s}`\n", .{ improved.len, plural(improved.len, "value", "values"), acceptCommand(allocator, target, false, true) });
        agentStatisticChanges(&doc, "  ", improved, false);
    }
    doc.p("- re-run: `{s}`\n", .{rerunCommand(allocator, target)});
    doc.p("- full report: `{s}/report.json` (format {s}); campaign log: `{s}`\n", .{ report_dir, report_format, log_path });
    return doc.buf.items;
}

fn checkAndExplore(allocator: Allocator, executable: []const u8, target: []const u8, options: Options, adapter: Adapter) !u8 {
    if (!commandIs(options.command, "run") and !commandIs(options.command, "explore") and options.arguments.len != 0) return error.UnexpectedCommandArgument;
    const report_dir = try createReportDirectory(allocator, options.report_dir);
    const log_path = try std.fs.path.join(allocator, &.{ report_dir, "run.log" });
    try writeFile(allocator, log_path, "");
    const baseline_path = try baselinePath(allocator, target, options.baseline);
    if (try pathsOverlap(allocator, report_dir, baseline_path)) return error.BaselineOverlapsReportDirectory;
    if ((commandIs(options.command, "run") or commandIs(options.command, "explore")) and try pathsOverlap(allocator, report_dir, options.corpus)) return error.CorpusOverlapsReportDirectory;
    var report = Report{ .target = target, .host_target = hostTarget(), .profile = options.profile, .command = options.command, .baseline_path = baseline_path, .provenance = options.provenance, .configuration = try configuration(allocator, options), .nothing_to_check = adapter.unchecked };
    checks_apply = adapter.checks;
    if (!checks_apply) {
        try reportNothing(allocator, &report, adapter.unchecked);
        try saveReport(allocator, report, report_dir);
        return outcomeExit(report.outcome);
    }
    const prepared = prepareSupervised(allocator, executable, report_dir, log_path, options.timeout_ms) catch |err| {
        report.outcome = "infrastructure_error";
        report.error_message = @errorName(err);
        report.exploration = .{ .status = "skipped", .skipped_reason = "example_preparation_failed" };
        try saveReport(allocator, report, report_dir);
        return 2;
    };
    report.preparation = prepared.evidence;
    if (commandIs(prepared.evidence.status, "failed")) {
        // The reason, such as an invalid goal inventory, is in the child's
        // output, which is all the log holds so far.
        if (!agent.enabled and try logSize(log_path) <= 16 * 1024) printLog(log_path, allocator) catch {};
        report.outcome = if (wasInterrupted()) "inconclusive" else "infrastructure_error";
        report.error_message = if (wasInterrupted()) interrupted_reason else prepared.evidence.error_message;
        report.exploration = .{ .status = "skipped", .skipped_reason = "example_preparation_failed" };
        try saveReport(allocator, report, report_dir);
        return outcomeExit(report.outcome);
    }
    const examples = prepared.examples;
    validateExamples(examples) catch |err| {
        report.outcome = "infrastructure_error";
        report.error_message = @errorName(err);
        report.exploration = .{ .status = "skipped", .skipped_reason = "invalid_example_inventory" };
        try saveReport(allocator, report, report_dir);
        return 2;
    };
    // Goals grade the campaign this command runs: its examples, then its
    // exploration. Acceptance is about allocation observations alone.
    const tally = try GoalTally.init(allocator, prepared.goals);
    const goals_required = !options.allow_unreached_goals and !commandIs(options.command, "accept");
    report.goals = try tally.report(allocator, goals_required);
    var report_diag: ReportDiagnostics = .{};
    const checking = !commandIs(options.command, "explore");
    if (checking) {
        var example_reports: std.ArrayList(ExampleReport) = .empty;
        var example_diags: std.ArrayList(ExampleDiagnostics) = .empty;
        var accepted: std.ArrayList(BaselineExample) = .empty;
        var valid = true;
        for (examples, 0..) |example, index| {
            var ex_diag: ExampleDiagnostics = .{};
            const result = try runExample(allocator, executable, example, index, report_dir, log_path, options, adapter, null, &ex_diag);
            if (suite_wire.active()) {
                _ = emitSuiteWitness(allocator, result.input_path, null);
                suite_wire.emit(.fuzz_example, result);
            }
            try example_reports.append(allocator, result);
            try example_diags.append(allocator, ex_diag);
            tally.example(result, example.bytes.len);
            if (!commandIs(result.outcome, "passed")) valid = false else try accepted.append(allocator, .{ .name = example.name, .revision = example.revision, .input_sha256 = result.input_sha256, .observations = result.observations.? });
        }
        report.examples = try example_reports.toOwnedSlice(allocator);
        report_diag.examples = try example_diags.toOwnedSlice(allocator);
        report.goals = try tally.report(allocator, goals_required);
        if (!valid) {
            report.outcome = examplesOutcome(report.examples);
            report.error_message = try exampleProblem(allocator, log_path, report.examples, report.outcome);
            report.baseline_status = "not_checked";
            report.exploration = .{ .status = "skipped", .skipped_reason = "example_checks_failed" };
            try saveReportWith(allocator, report, report_dir, report_diag);
            return outcomeExit(report.outcome);
        }
        const current = BaselineEntry{ .host_target = hostTarget(), .profile = options.profile, .metric_version = metric_version, .examples = accepted.items };
        if (commandIs(options.command, "accept") and examples.len == 0) {
            report.outcome = "infrastructure_error";
            report.baseline_status = "not_checked";
            report.error_message = "CannotAcceptEmptyExampleInventory";
            try saveReportWith(allocator, report, report_dir, report_diag);
            return 2;
        }
        const prior = baselineLoad(allocator, baseline_path, target) catch |err| {
            report.outcome = "infrastructure_error";
            report.baseline_status = "invalid";
            report.error_message = @errorName(err);
            report.exploration = .{ .status = "skipped", .skipped_reason = "baseline_unreadable" };
            try saveReportWith(allocator, report, report_dir, report_diag);
            return 2;
        };
        var accepted_entry: ?BaselineEntry = null;
        if (prior) |baseline| for (baseline.entries) |entry| {
            if (commandIs(entry.host_target, current.host_target) and commandIs(entry.profile, current.profile)) {
                accepted_entry = entry;
                break;
            }
        };
        baseline_option = options.baseline;
        profile_option = options.profile;
        if (accepted_entry) |entry| {
            report.baseline_comparison = try compareEntries(allocator, entry, current);
        } else if (commandIs(options.command, "accept")) report.baseline_comparison.changed_examples = try newExamples(allocator, current);
        if (commandIs(options.command, "accept") and report.baseline_comparison.exceeded.len != 0 and !options.allow_increase) {
            // A ceiling rises only by an explicit choice. Nothing is written.
            report.outcome = "finding";
            report.baseline_status = "exceeded";
            report.baseline_comparison.next_command = acceptCommand(allocator, target, true, false);
            try saveReportWith(allocator, report, report_dir, report_diag);
            return 1;
        }
        if (commandIs(options.command, "accept")) {
            const updated = try replaceEntry(allocator, prior, target, current);
            const updated_bytes = try json(allocator, updated);
            report.baseline_status = "accepted";
            // Complete every fallible evidence write before committing the
            // baseline. There are no required filesystem writes after commit.
            writeReportFiles(allocator, report, report_dir, report_diag) catch |err| {
                report.outcome = "infrastructure_error";
                report.baseline_status = "write_failed";
                report.error_message = @errorName(err);
                const failed_report_path = try std.fs.path.join(allocator, &.{ report_dir, "report.json" });
                atomicWrite(allocator, failed_report_path, try json(allocator, report)) catch {};
                printConsole(allocator, report, report_dir, report_diag) catch {};
                return 2;
            };
            atomicWrite(allocator, baseline_path, updated_bytes) catch |err| {
                report.outcome = "infrastructure_error";
                report.baseline_status = "write_failed";
                report.error_message = @errorName(err);
                try saveReportWith(allocator, report, report_dir, report_diag);
                return 2;
            };
            // A console allocation failure cannot turn a committed acceptance
            // into a failed transaction. All durable outputs already exist.
            printConsole(allocator, report, report_dir, report_diag) catch {};
            return 0;
        } else if (accepted_entry == null) {
            report.baseline_status = "unbaselined";
            if (examples.len != 0) report.baseline_comparison.next_command = acceptCommand(allocator, target, false, false);
        } else {
            // Values at or below their ceilings pass. One above is a finding;
            // an example whose input or regions changed has no ceiling yet.
            const comparison = &report.baseline_comparison;
            report.baseline_status = comparison.status();
            if (!commandIs(report.baseline_status, "matched")) comparison.next_command = acceptCommand(allocator, target, comparison.exceeded.len != 0, false);
            if (comparison.exceeded.len != 0 or comparison.changed_examples.len != 0) {
                const exceeded = comparison.exceeded.len != 0;
                report.outcome = if (exceeded) "finding" else "baseline_changed";
                report.exploration = .{ .status = "skipped", .skipped_reason = if (exceeded) "baseline_exceeded" else "baseline_changed" };
                try saveReportWith(allocator, report, report_dir, report_diag);
                return 1;
            }
        }
    }
    if (checkedNothing(report)) {
        // A limit or a goal cannot be judged on no input either.
        const own: verdicts.Nothing = .{ .target = target, .reason = if (recorded_input) no_recording else no_example };
        try reportNothing(allocator, &report, try std.mem.concat(allocator, verdicts.Nothing, &.{ &.{own}, adapter.unchecked }));
    } else if (commandIs(options.command, "run") or commandIs(options.command, "explore")) {
        report.exploration = try exploration(allocator, executable, report_dir, log_path, options, examples, tally, adapter, &report_diag.exploration);
        report.goals = try tally.report(allocator, goals_required);
        if (!commandIs(report.exploration.status, "passed")) report.outcome = report.exploration.status;
        report.error_message = report_diag.exploration.reason;
        if (report_diag.exploration.host_failed) {
            report.outcome = "infrastructure_error";
            report.error_message = try hostFailure(allocator, log_path, report.exploration.log.?);
        }
    } else if (commandIs(report.outcome, "passed")) if (try unjudgedGrowth(allocator, null)) |why| {
        report.outcome = "inconclusive";
        report.error_message = why;
    };
    // No rule broke, and the campaign did not exercise what the target says a
    // campaign must. That is missing evidence, never a finding.
    if (commandIs(report.outcome, "passed") and report.goals.required and commandIs(report.goals.status, "unreached")) report.outcome = "inconclusive";
    try saveReportWith(allocator, report, report_dir, report_diag);
    if (options.suite_shrink) emitSuiteShrink(allocator, executable, report_dir, report.exploration) catch {};
    return outcomeExit(report.outcome);
}

/// Why no verdict was reached, in the words of the process that gave up.
fn hostFailure(allocator: Allocator, log_path: []const u8, span: LogSpan) ![]const u8 {
    const facts = logFacts(allocator, log_path, span);
    return verdicts.reason(allocator, "infrastructure_error", if (facts.messages.len != 0) facts.messages else facts.tail);
}

fn exampleProblem(allocator: Allocator, log_path: []const u8, examples: []const ExampleReport, outcome: []const u8) !?[]const u8 {
    const wanted = if (commandIs(outcome, "infrastructure_error")) "error" else if (commandIs(outcome, "inconclusive")) "stopped" else return null;
    for (examples) |example| if (commandIs(example.outcome, wanted)) {
        const why = if (commandIs(wanted, "error")) try hostFailure(allocator, log_path, example.log) else (try ChildEnd.read(allocator, log_path, example.log, example.termination)).why(allocator);
        return if (commandIs(example.revision, "replay")) why else try std.fmt.allocPrint(allocator, "example {s}: {s}", .{ example.name, why });
    };
    return null;
}

fn emitSuiteShrink(allocator: Allocator, executable: []const u8, report_dir: []const u8, exploration_report: ExplorationReport) !void {
    const kind = exploration_report.finding_kind orelse return;
    if (!commandIs(kind, "roc_crash") and !commandIs(kind, "assertion") and !commandIs(kind, "performance_budget") and !commandIs(kind, "leak")) return;
    if (!exploration_report.original_input_complete or (exploration_report.original_input_length orelse 0) == 0) return;
    const input = exploration_report.original_input orelse return;
    const original_hash = exploration_report.original_input_sha256 orelse return;
    const output = try std.fs.path.join(allocator, &.{ report_dir, "minimized.bin" });
    const shrink_report = try std.fs.path.join(allocator, &.{ report_dir, "minimize" });
    const start = monotonicMilliseconds();
    const result = findingCommand(allocator, executable, .{
        .command = "minimize",
        .arguments = &.{ input, output },
        .time_seconds = 1,
        .timeout_ms = 1000,
        .report_dir = shrink_report,
    }) catch 2;
    const duration = monotonicMilliseconds() - start;
    var minimized_hash: ?[]const u8 = null;
    var steps: ?usize = null;
    if (result == 0) {
        const bytes = readFile(allocator, output, max_input_len) catch null;
        if (bytes != null and bytes.?.len < exploration_report.original_input_length.?) {
            const verification_output = try std.fs.path.join(allocator, &.{ report_dir, "minimized-result.json" });
            const verification_log = try std.fs.path.join(allocator, &.{ report_dir, "minimized-replay.log" });
            const verdict = try runChild(allocator, &.{ executable, "__quality-worker", output, verification_output, "run" }, verification_log, 1000);
            const span: LogSpan = .{ .length = try logSize(verification_log) };
            const smaller = try ChildEnd.read(allocator, verification_log, span, verdict);
            const original = try failureOf(allocator, kind, logFacts(allocator, try std.fs.path.join(allocator, &.{ report_dir, "run.log" }), exploration_report.log orelse .{}), null);
            if (smaller.finding()) |again| if (original.eql(try failureOf(allocator, again, logFacts(allocator, verification_log, span), null))) {
                var preview = try SuiteWitnessPreview.prepare(allocator, report_dir);
                minimized_hash = preview.emit(allocator, output) catch null;
                const log = try std.fs.path.join(allocator, &.{ shrink_report, "run.log" });
                if (readFile(allocator, log, max_json_len)) |contents| {
                    steps = acceptedShrinkSteps(contents, exploration_report.original_input_length.?, bytes.?.len);
                } else |_| {}
            };
        }
    }
    // The minimizer keeps a smaller input that fails for another reason aside.
    const other = try std.fmt.allocPrint(allocator, "{s}.other", .{output});
    if (std.Io.Dir.cwd().access(io(), other, .{})) |_| {
        var preview = try SuiteWitnessPreview.prepare(allocator, report_dir);
        const sha = preview.emit(allocator, other) catch null;
        suite_wire.emit(.worker_note, .{ .severity = "warning", .code = "other_failure", .trust_level = "full", .message = "While shrinking this failure, a smaller input failed for what looks like another reason. It is kept as an input of its own.", .details = .{ .input_sha256 = sha } });
    } else |_| {}
    suite_wire.emit(.fuzz_shrink, .{ .original_sha256 = original_hash, .minimized_sha256 = minimized_hash, .steps = steps, .duration_ms = duration });
}

/// The minimizer announces each input before trying the next shrink.
fn acceptedShrinkSteps(log: []const u8, original: u64, reduced: usize) ?usize {
    var previous = original;
    var seen = false;
    var steps: usize = 0;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "CRASH_MIN: minimizing crash input:") or !std.mem.endsWith(u8, line, " bytes)")) continue;
        const start = std.mem.lastIndexOfScalar(u8, line, '(') orelse continue;
        const size = std.fmt.parseUnsigned(u64, line[start + 1 .. line.len - " bytes)".len], 10) catch continue;
        if (size > previous or size < reduced) continue;
        seen = true;
        if (size < previous) {
            steps += 1;
            previous = size;
        }
    }
    if (!seen) return null;
    // A timed-out search can leave a verified reduction before its next
    // round announces the newly written witness.
    return steps + @intFromBool(reduced < previous);
}

test "shrink rounds count only retained size reductions" {
    const log =
        \\CRASH_MIN: minimizing crash input: 'original' (15 bytes)
        \\CRASH_MIN: minimizing crash input: 'candidate' (9 bytes)
        \\CRASH_MIN: minimizing crash input: 'candidate' (7 bytes)
        \\CRASH_MIN: minimizing crash input: 'candidate' (6 bytes)
        \\CRASH_MIN: minimizing crash input: 'candidate' (5 bytes)
        \\CRASH_MIN: minimizing crash input: 'candidate' (3 bytes)
    ;
    try std.testing.expectEqual(@as(?usize, 5), acceptedShrinkSteps(log, 15, 3));
    try std.testing.expectEqual(@as(?usize, 1), acceptedShrinkSteps(log[0..std.mem.indexOfScalar(u8, log, '\n').?], 15, 9));
    try std.testing.expectEqual(@as(?usize, null), acceptedShrinkSteps("", 15, 3));
}

fn runInputCommand(allocator: Allocator, executable: []const u8, target: []const u8, options: Options, adapter: Adapter) !u8 {
    if (options.arguments.len != 1) return error.ExpectedOneInput;
    const report_dir = try createReportDirectory(allocator, options.report_dir);
    const input = options.arguments[0];
    const original = if (from_recording) |source| source.original else null;
    if (!commandIs(options.command, "replay") or original == null) return runInput(allocator, executable, target, options, adapter, input, report_dir, true);
    // The smaller input may fail for another reason than the one found, so a
    // finding is gone only when both pass.
    const smaller = try runInput(allocator, executable, target, options, adapter, input, report_dir, false);
    if (smaller != 0) return smaller;
    return runInput(allocator, executable, target, options, adapter, original.?, try createReportDirectory(allocator, try std.fs.path.join(allocator, &.{ report_dir, "original" })), true);
}

/// Run one saved input. A pass is reported only when it is the `last` one.
fn runInput(allocator: Allocator, executable: []const u8, target: []const u8, options: Options, adapter: Adapter, input: []const u8, report_dir: []const u8, last: bool) !u8 {
    const log_path = try std.fs.path.join(allocator, &.{ report_dir, "run.log" });
    const bytes = try readFile(allocator, input, max_recording_len);
    const example = Example{ .name = input, .revision = "replay", .bytes = bytes };
    if (commandIs(options.command, "show")) {
        const input_path = try std.fs.path.join(allocator, &.{ report_dir, "input.bin" });
        const shown_path = try std.fs.path.join(allocator, &.{ report_dir, "shown.txt" });
        try writeFile(allocator, input_path, bytes);
        const argv = [_][]const u8{ executable, "__quality-worker", input_path, shown_path, "show" };
        const result = try runChild(allocator, &argv, log_path, inputDeadline(options.timeout_ms));
        if (!result.passed()) return if (wasInterrupted()) interrupted_exit else 1;
        writeFd(1, try readFile(allocator, shown_path, max_json_len));
        writeFd(1, "\n");
        return 0;
    }
    var goals_declared: u64 = 0;
    var ex_diag: ExampleDiagnostics = .{};
    const result = try runExample(allocator, executable, example, 0, report_dir, log_path, options, adapter, &goals_declared, &ex_diag);
    if (commandIs(options.command, "measure")) {
        if (result.observations) |observations| {
            writeFd(1, try json(allocator, observations));
            writeFd(1, "\n");
        }
    }
    if (options.detailed) if (result.diagnostics) |diagnostic| {
        const trace_path = try std.fs.path.join(allocator, &.{ report_dir, "trace.json" });
        try atomicWrite(allocator, trace_path, try json(allocator, diagnostic));
    };
    const passed = commandIs(result.outcome, "passed");
    if (passed and !last) return 0;
    const doubt: ?[]const u8 = if (passed and commandIs(options.command, "replay")) (if (from_recording) |source| source.doubt else null) else null;
    const reports = try allocator.alloc(ExampleReport, 1);
    reports[0] = result;
    const example_diags = try allocator.alloc(ExampleDiagnostics, 1);
    example_diags[0] = ex_diag;
    const outcome = if (doubt != null) "inconclusive" else examplesOutcome(reports);
    const report = Report{
        .target = target,
        .host_target = hostTarget(),
        .profile = options.profile,
        .command = options.command,
        .outcome = outcome,
        .error_message = doubt orelse try exampleProblem(allocator, log_path, reports, outcome),
        .baseline_path = try baselinePath(allocator, target, options.baseline),
        .examples = reports,
        .provenance = options.provenance,
        .configuration = try configuration(allocator, options),
        .goals = .{
            // One input is not a campaign: `examples[0].goals_reached` names what
            // it reached, and no goal is graded.
            .declared = goals_declared,
            .reached = if (result.goals_reached) |reached| reached.len else 0,
        },
    };
    try saveReportWith(allocator, report, report_dir, .{ .examples = example_diags });
    return outcomeExit(outcome);
}

fn retain(allocator: Allocator, argc: usize, argv: [*][*:0]u8, executable: []const u8) !u8 {
    if (argc < 5 or argc > 7) return error.RetainRequiresInputNameOutput;
    const input = std.mem.span(argv[2]);
    var name: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var i: usize = 3;
    while (i < argc) : (i += 1) {
        const flag = std.mem.span(argv[i]);
        if (valueAfter(flag, "--name=")) |value| {
            if (name != null) return error.InvalidRetainOption;
            name = value;
        } else if (valueAfter(flag, "--output=")) |value| {
            if (output != null) return error.InvalidRetainOption;
            output = value;
        } else if (commandIs(flag, "--name") and name == null and i + 1 < argc) {
            i += 1;
            name = std.mem.span(argv[i]);
        } else if (commandIs(flag, "--output") and output == null and i + 1 < argc) {
            i += 1;
            output = std.mem.span(argv[i]);
        } else return error.InvalidRetainOption;
    }
    const retained_name = name orelse return error.MissingRetainName;
    const directory = output orelse return error.MissingRetainOutput;
    if (retained_name.len == 0 or directory.len == 0 or commandIs(retained_name, ".") or commandIs(retained_name, "..")) return error.InvalidRetainName;
    for (retained_name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return error.InvalidRetainName;
    const bytes = try readFile(allocator, input, max_input_len);
    try std.Io.Dir.createDirPath(.cwd(), io(), directory);
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}.bin", .{ directory, retained_name });
    // Retention must not silently replace a witness with a different input.
    const existing = readFile(allocator, path, max_input_len) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |old| if (!std.mem.eql(u8, old, bytes)) return error.RetainedWitnessAlreadyExists;
    try atomicWrite(allocator, path, bytes);
    // Save the original before attempting arbitrary target rendering. Rendering
    // has the same fresh-process isolation and deadline as replay and checking.
    const report_dir = try createReportDirectory(allocator, null);
    const shown_path = try std.fs.path.join(allocator, &.{ report_dir, "shown.txt" });
    const log_path = try std.fs.path.join(allocator, &.{ report_dir, "run.log" });
    const child_arguments = [_][]const u8{ executable, "__quality-worker", path, shown_path, "show" };
    const rendering = try runChild(allocator, &child_arguments, log_path, 10_000);
    const shown_text = if (rendering.passed()) try readFile(allocator, shown_path, max_json_len) else null;
    writeFd(1, "Fuzz.saved({\n    name: ");
    writeFd(1, try json(allocator, retained_name));
    writeFd(1, ",\n    revision: \"1\",\n    bytes: [");
    for (bytes, 0..) |byte, index| {
        if (index != 0) writeFd(1, ", ");
        writeFd(1, try std.fmt.allocPrint(allocator, "{d}", .{byte}));
    }
    if (shown_text) |txt| {
        writeFd(1, "],\n    shown_sha256: ");
        writeFd(1, try json(allocator, try hash(allocator, txt)));
        writeFd(1, ",\n})\n\nDecoded representative:\n");
        writeFd(1, txt);
    } else {
        writeFd(1, "],\n})\n\nDecoded representative:\nunavailable: rendering failed or exceeded its deadline; original bytes are retained");
    }
    writeFd(1, "\nOriginal witness: ");
    writeFd(1, path);
    writeFd(1, "\n");
    return if (rendering.passed()) 0 else 1;
}

/// Resolve existing parents too, so a new output below a symlink cannot hide
/// that it overlaps the input directory.
fn canonicalPath(allocator: Allocator, path: []const u8) ![]const u8 {
    const absolute = if (std.fs.path.isAbsolute(path)) try allocator.dupe(u8, path) else try std.fs.path.join(allocator, &.{ try std.process.currentPathAlloc(io(), allocator), path });
    return std.Io.Dir.cwd().realPathFileAlloc(io(), absolute, allocator) catch |err| switch (err) {
        error.FileNotFound => {
            const parent = std.fs.path.dirname(absolute) orelse return err;
            return std.fs.path.resolve(allocator, &.{ try canonicalPath(allocator, parent), std.fs.path.basename(absolute) });
        },
        else => return err,
    };
}

fn sameFile(allocator: Allocator, input: []const u8, output: []const u8) !bool {
    if (std.mem.eql(u8, try canonicalPath(allocator, input), try canonicalPath(allocator, output))) return true;
    const input_z = try allocator.dupeSentinel(u8, input, 0);
    const output_z = try allocator.dupeSentinel(u8, output, 0);
    if (native.windows) return switch (native.star_same_file(input_z, output_z)) {
        0 => false,
        1 => true,
        else => error.FileIdentityUnavailable,
    };
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var first = std.mem.zeroes(linux.Statx);
        var second = std.mem.zeroes(linux.Statx);
        while (true) switch (linux.errno(linux.statx(linux.AT.FDCWD, input_z.ptr, 0, .{ .INO = true }, &first))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.CannotInspectInput,
        };
        while (true) switch (linux.errno(linux.statx(linux.AT.FDCWD, output_z.ptr, 0, .{ .INO = true }, &second))) {
            .SUCCESS => break,
            .INTR => continue,
            .NOENT => return false,
            else => return error.CannotInspectOutput,
        };
        if (!first.mask.INO or !second.mask.INO) return error.FileIdentityUnavailable;
        return first.dev_major == second.dev_major and first.dev_minor == second.dev_minor and first.ino == second.ino;
    } else {
        var first: std.c.Stat = undefined;
        var second: std.c.Stat = undefined;
        if (std.c.fstatat(std.c.AT.FDCWD, input_z.ptr, &first, 0) != 0) return error.CannotInspectInput;
        if (std.c.fstatat(std.c.AT.FDCWD, output_z.ptr, &second, 0) != 0) {
            return switch (std.posix.errno(@as(c_int, -1))) {
                .NOENT => false,
                else => error.CannotInspectOutput,
            };
        }
        return first.dev == second.dev and first.ino == second.ino;
    }
}

fn requireEmptyDirectory(path: []const u8) !void {
    var directory = std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer directory.close(io());
    var iterator = directory.iterate();
    if (try iterator.next(io()) != null) return error.OutputDirectoryNotEmpty;
}

fn printLog(path: []const u8, allocator: Allocator) !void {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    const file = native.fopen(path_z.ptr, "rb") orelse return error.CannotReadLog;
    defer _ = std.c.fclose(file);
    var buffer: [64 * 1024]u8 = undefined;
    while (true) {
        const count = std.c.fread(&buffer, 1, buffer.len, file);
        if (count == 0) break;
        writeFd(2, buffer[0..count]);
    }
    if (ferror(file) != 0) return error.CannotReadLog;
}

/// Verify in one fresh supervised worker that `candidate_path` fails with
/// `[roc-star budget exceeded]`. Returns null when verified, or a diagnostic
/// describing what happened instead.
fn verifyBudgetExceeded(allocator: Allocator, executable: []const u8, candidate_path: []const u8, staging: []const u8, timeout_ms: u64) !?[]const u8 {
    const verify_out = try std.fs.path.join(allocator, &.{ staging, "budget-verify.json" });
    const verify_log = try std.fs.path.join(allocator, &.{ staging, "budget-verify.log" });
    const verify_deadline = inputDeadline(timeout_ms);
    const verify_result = try runChild(allocator, &.{ executable, "__quality-worker", candidate_path, verify_out, "run" }, verify_log, verify_deadline);
    const span: LogSpan = .{ .length = try logSize(verify_log) };
    const facts = logFacts(allocator, verify_log, span);
    if (verify_result.timed_out) {
        return "minimization candidate timed out instead of failing with [roc-star budget exceeded]";
    }
    if (verify_result.passed()) {
        return "minimization candidate exited 0 instead of failing with [roc-star budget exceeded]";
    }
    const kind = (try classifyFinding(allocator, verify_log, span, verify_result)) orelse "";
    const saw_budget = for (facts.messages) |message| {
        if (std.mem.indexOf(u8, message, "[roc-star budget exceeded]") != null) break true;
    } else false;
    if (saw_budget and commandIs(kind, "performance_budget")) return null;
    if (facts.messages.len > 0) return facts.messages[0];
    if (kind.len > 0) return try std.fmt.allocPrint(allocator, "minimization candidate failed with {s} instead of [roc-star budget exceeded]", .{kind});
    return "minimization candidate did not fail with [roc-star budget exceeded]";
}

fn findingCommand(allocator: Allocator, executable: []const u8, options: Options) !u8 {
    if (options.arguments.len != 2) return error.ExpectedInputAndOutput;
    if (options.baseline != null or !commandIs(options.profile, "default") or options.detailed or options.no_detect_leaks) return error.UnsupportedFindingOption;
    const input = options.arguments[0];
    const output = options.arguments[1];
    const minimizing = commandIs(options.command, "minimize");
    const input_path = try canonicalPath(allocator, input);
    const output_path = try canonicalPath(allocator, output);
    if (minimizing) {
        if (try sameFile(allocator, input, output)) return error.InputAndOutputAreSameFile;
    } else {
        if (try pathsOverlap(allocator, input_path, output_path)) return error.InputAndOutputDirectoriesOverlap;
        var directory = try std.Io.Dir.cwd().openDir(io(), input_path, .{});
        directory.close(io());
        try requireEmptyDirectory(output_path);
    }
    const original = if (minimizing) try readFile(allocator, input, max_input_len) else &.{};
    const report_dir = try createReportDirectory(allocator, options.report_dir);
    const report_path = try canonicalPath(allocator, report_dir);
    if (try pathsOverlap(allocator, report_path, input_path) or try pathsOverlap(allocator, report_path, output_path)) return error.FindingPathsOverlapReportDirectory;
    const log_path = try std.fs.path.join(allocator, &.{ report_dir, "run.log" });
    const seconds = options.time_seconds orelse 60;
    if (seconds == 0) return error.FindingBudgetMustBePositive;
    var engine: Engine = .{
        .allocator = allocator,
        .executable = executable,
        .log_path = log_path,
        .timeout = try std.fmt.allocPrint(allocator, "-timeout={d}", .{options.timeout_ms / 1000}),
        .grace_ms = try std.math.add(u64, options.timeout_ms, 5000),
        .started_ms = monotonicMilliseconds(),
        .budget_ms = try std.math.mul(u64, seconds, 1000),
    };
    for (options.exploration_options) |argument| {
        if (valueAfter(argument, "--runs=")) |value| {
            engine.runs = try std.fmt.parseUnsigned(u64, value, 10);
        } else if (!std.mem.startsWith(u8, argument, "--time=") and !std.mem.startsWith(u8, argument, "--timeout=")) return error.UnsupportedFindingOption;
    }
    var finding: FindingRun = .{ .command = options.command, .input = input, .output = output, .log_path = log_path, .original_len = original.len };
    if (!minimizing) {
        try std.Io.Dir.createDirPath(.cwd(), io(), output_path);
        const control = try std.fs.path.join(allocator, &.{ report_path, "merge.txt" });
        defer std.Io.Dir.cwd().deleteFile(io(), control) catch {};
        const failure = try engine.reduceCorpus(input_path, output_path, control);
        finding.timed_out = engine.timed_out;
        finding.exit = if (failure == null) 0 else 1;
        finding.error_message = failure;
        if (agent.enabled) printFindingRun(allocator, finding) else {
            try printLog(log_path, allocator);
            if (failure) |reason| writeFd(2, try std.fmt.allocPrint(allocator, "roc-star: reduce-corpus failed: {s}\n", .{reason}));
        }
        return finding.exit;
    }
    if (std.fs.path.dirname(output_path)) |parent| try std.Io.Dir.createDirPath(.cwd(), io(), parent);
    const staging = try std.fmt.allocPrintSentinel(allocator, "{s}.minimize-XXXXXX", .{output_path}, 0);
    if (mkdtemp(staging.ptr) == null) return error.CannotCreateMinimizationDirectory;
    defer std.Io.Dir.cwd().deleteTree(io(), staging) catch {};
    const staged_input = try std.fs.path.join(allocator, &.{ staging, "input.bin" });
    try writeFile(allocator, staged_input, original);
    const smaller = engine.minimizeInput(staged_input, original, staging) catch |err| {
        if (err == error.EngineDidNotRunTheInput) try printLog(log_path, allocator);
        return err;
    };
    finding.search = engine.search;
    if (!agent.enabled) try printLog(log_path, allocator);
    if (engine.other) |other| {
        // A second bug is worth as much as the first one.
        const path = try std.fmt.allocPrint(allocator, "{s}.other", .{output});
        try atomicWrite(allocator, path, try readFile(allocator, other.path, max_input_len));
        finding.other = .{ .path = path, .len = other.len, .failure = other.failure };
    }
    finding.failure = engine.failure;
    const kept = smaller orelse {
        finding.exit = 1;
        finding.error_message = if (engine.search.why.len != 0) try std.fmt.allocPrint(allocator, "the input got no verdict, so there is no failure to keep: {s}", .{engine.search.why}) else "the input did not fail when it was run again, so there is nothing to minimize";
        if (agent.enabled) printFindingRun(allocator, finding) else writeFd(2, try std.fmt.allocPrint(allocator, "roc-star: minimize failed: {s}\n", .{finding.error_message.?}));
        return 1;
    };
    const candidate = try readFile(allocator, kept, max_input_len);
    if (options.require_budget_exceeded and !wasInterrupted()) {
        if (try verifyBudgetExceeded(allocator, executable, kept, staging, options.timeout_ms)) |reason| {
            finding.exit = 1;
            finding.error_message = reason;
            if (agent.enabled) {
                printFindingRun(allocator, finding);
            } else writeFd(2, try std.fmt.allocPrint(allocator, "roc-star: minimize --keep-cost rejected witness ({d} of {d} bytes): {s}\n", .{ candidate.len, original.len, reason }));
            return 1;
        }
    }
    // With no smaller input the command's output contract still holds, with
    // the exact original storage witness.
    const replaced = if (std.Io.Dir.cwd().statFile(io(), output, .{})) |_| true else |_| false;
    try atomicWrite(allocator, output, candidate);
    finding.reduced_len = candidate.len;
    finding.exit = if (wasInterrupted()) interrupted_exit else 0;
    finding.replaced = replaced;
    if (agent.enabled) printFindingRun(allocator, finding) else {
        writeFd(2, try std.fmt.allocPrint(allocator, "roc-star: {s} ({d} of {d} bytes) in {s}{s}\n  {s}\nNext:\n  replay it: {s}\n", .{
            if (candidate.len < original.len) "smaller failing input" else "no smaller failing input; a copy",
            candidate.len,
            original.len,
            output,
            if (replaced) ", which replaced an earlier file" else "",
            try engine.search.text(allocator),
            agentCommand(allocator, current_target, concat(allocator, &.{ "replay", output }, budgetArguments(allocator))),
        }));
        if (finding.other) |other| writeFd(2, try std.fmt.allocPrint(allocator, "An even smaller input seems to fail for another reason, so it was not used. It is kept in {s} ({d} bytes).\n  this failure: {s}\n  the other: {s}\n  replay the other: {s}\n", .{
            other.path,
            other.len,
            engine.failure.?.message,
            other.failure.message,
            agentCommand(allocator, current_target, concat(allocator, &.{ "replay", other.path }, budgetArguments(allocator))),
        }));
    }
    return finding.exit;
}

const OtherFailure = struct { path: []const u8, len: usize, failure: InputFailure };

/// One failure of one input: `message` is for the reader, and two failures
/// with the same `identity` are taken for the same bug.
const InputFailure = struct {
    identity: []const u8,
    message: []const u8,

    fn eql(self: InputFailure, other: InputFailure) bool {
        return std.mem.eql(u8, self.identity, other.identity);
    }
};

/// A failure is known by its kind, and then by what broke and not by the
/// values it broke on: the metric over its budget, the trace rule, or the
/// check of the platform. A crash or `expect` of the program's own says that
/// only in its message, so there this is a guess (see `withoutValues`), and
/// whoever acts on it tells the reader both messages.
fn failureOf(allocator: Allocator, kind: []const u8, facts: LogFacts, trace_rule: ?[]const u8) !InputFailure {
    const found = try suite_reasons.finding(allocator, kind, facts.messages);
    const what = if (commandIs(kind, "performance_budget"))
        found.budget_metric orelse ""
    else if (commandIs(kind, "trace_violation"))
        try withoutValues(allocator, trace_rule orelse "")
    else if (commandIs(kind, "roc_crash") and facts.check != null)
        facts.check.?
    else if (commandIs(kind, "roc_crash") or commandIs(kind, "assertion"))
        try withoutValues(allocator, found.message)
    else
        "";
    return .{
        .identity = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ kind, what }),
        .message = if (commandIs(kind, "trace_violation")) trace_rule orelse found.message else found.message,
    };
}

/// `text` with each number, quoted string and bracketed value replaced by a
/// mark, since those are where a message holds values.
fn withoutValues(allocator: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < text.len) {
        const byte = text[at];
        const signed = byte == '-' and at + 1 < text.len and std.ascii.isDigit(text[at + 1]);
        if (std.ascii.isDigit(byte) or signed) {
            at += 1;
            while (at < text.len) : (at += 1) {
                const next = text[at];
                if (std.ascii.isDigit(next) or next == '_') continue;
                const more = at + 1 < text.len and std.ascii.isDigit(text[at + 1]);
                if (more and next == '.') continue;
                break;
            }
            try out.append(allocator, '#');
        } else if (closing(text, at)) |end| {
            try out.appendSlice(allocator, &.{ byte, text[end] });
            at = end + 1;
        } else {
            try out.append(allocator, byte);
            at += 1;
        }
    }
    return out.items;
}

/// Where the quoted string or bracketed value that starts at `at` ends.
fn closing(text: []const u8, at: usize) ?usize {
    const pair = std.mem.indexOfScalar(u8, "([{\"", text[at]) orelse return null;
    if (text[at] == '"') {
        var i = at + 1;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\') i += 1 else if (text[i] == '"') return i;
        }
        return null;
    }
    const end = ")]}"[pair];
    var depth: usize = 0;
    var i = at;
    while (i < text.len) : (i += 1) {
        if (text[i] == '"') {
            i = closing(text, i) orelse i;
        } else if (text[i] == text[at]) {
            depth += 1;
        } else if (text[i] == end) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

test "the same failure on other values keeps its identity" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const crash = "[roc crashed] ";
    const same = [_][2][]const u8{
        .{ "index 12 of 7", "index -3 of 1_000.25" },
        .{ "no key \"a \\\" b\" here", "no key \"\" here" },
        .{ "bad value { x: [1, 2], y: \"}\" } found", "bad value { x: [] } found" },
        .{ "Pop([1, (2)]) is wrong", "Pop([]) is wrong" },
        .{ "a lone \" and [ stay", "a lone \" and [ stay" },
    };
    for (same) |pair| {
        const one = try failureOf(arena, "roc_crash", .{ .messages = &.{try std.mem.concat(arena, u8, &.{ crash, pair[0] })} }, null);
        const other = try failureOf(arena, "roc_crash", .{ .messages = &.{try std.mem.concat(arena, u8, &.{ crash, pair[1] })} }, null);
        try std.testing.expectEqualStrings(one.identity, other.identity);
    }
    const distinct = [_]InputFailure{
        try failureOf(arena, "roc_crash", .{ .messages = &.{crash ++ "BUG ONE"} }, null),
        try failureOf(arena, "roc_crash", .{ .messages = &.{crash ++ "BUG TWO"} }, null),
        try failureOf(arena, "assertion", .{ .messages = &.{"[roc expect failed] BUG ONE"} }, null),
        try failureOf(arena, "leak", .{ .messages = &.{"[roc-star leak] 3 allocation(s)"} }, null),
        try failureOf(arena, "performance_budget", .{ .messages = &.{"[roc-star budget exceeded] allocs: measured 9 (x), budget 3 (y)"} }, null),
        try failureOf(arena, "performance_budget", .{ .messages = &.{"[roc-star budget exceeded] ns: measured 9 (x), budget 3 (y)"} }, null),
        try failureOf(arena, "trace_violation", .{}, "Trace rule: `a` must not happen"),
        try failureOf(arena, "trace_violation", .{}, "Trace rule: `b` must not happen"),
        try failureOf(arena, "roc_crash", .{ .messages = &.{crash ++ "Violated"}, .check = "walk: rule one" }, null),
        try failureOf(arena, "roc_crash", .{ .messages = &.{crash ++ "Violated"}, .check = "walk: rule two" }, null),
    };
    for (distinct, 0..) |one, i| for (distinct[i + 1 ..]) |other| try std.testing.expect(!one.eql(other));
    // The platform's name for a check wins over what the message holds.
    const after_three = try failureOf(arena, "roc_crash", .{ .messages = &.{crash ++ "Violated after Up, Up"}, .check = "walk: rule one" }, null);
    try std.testing.expect(after_three.eql(distinct[8]));
}

/// Minimization by the search in minimize.zig, and corpus reduction over
/// libFuzzer's single steps.
///
/// libFuzzer has a loop of its own for each (`-minimize_crash=1`, `-merge=1`).
/// The first mutates at random until its time is up, so it cannot say that it
/// is done. Both restart the program through a shell with unquoted arguments. That
/// fails wherever the executable or a file has a space in its path, on Windows
/// also where it is named with `/` or without `.exe`, and a merge then reports
/// success with an empty corpus. So the loops are here, and each step is a
/// supervised child with exact arguments.
const Engine = struct {
    allocator: Allocator,
    executable: []const u8,
    log_path: []const u8,
    timeout: []const u8,
    /// The most inputs that a search may run.
    runs: u64 = std.math.maxInt(u64),
    /// What one step may take beyond the budget.
    grace_ms: u64,
    started_ms: u64,
    budget_ms: u64,
    timed_out: bool = false,
    /// How the input to minimize fails, and the shortest input found that
    /// fails in another way.
    failure: ?InputFailure = null,
    other: ?OtherFailure = null,
    /// How the search ended, and what it did.
    search: Search = .{},

    const Search = struct {
        /// `not_started`: the input could not be judged itself.
        ended: enum { not_started, whole_pass, time, runs, interrupted, broken_off } = .not_started,
        /// The smaller inputs that were tried since the last one that was kept.
        changes: u64 = 0,
        random: u64 = 0,
        runs: u64 = 0,
        /// The result is too long for every change to be tried.
        cut_short: bool = false,
        /// How many of them ended without a verdict, and why the last one did.
        unjudged: u64 = 0,
        why: []const u8 = "",

        /// Whether the search tried all that it has for the result.
        fn complete(self: Search) bool {
            return self.ended == .whole_pass and self.unjudged == 0;
        }

        /// What is known of inputs that are smaller than the result.
        fn text(self: Search, allocator: Allocator) ![]const u8 {
            return switch (self.ended) {
                .not_started => unreachable,
                .whole_pass => if (self.unjudged == 0)
                    if (self.changes + self.random == 0) "no smaller input: there is none to try" else if (self.cut_short) try std.fmt.allocPrint(allocator, "no smaller input in {d} {s} and {d} random {s}; the input is too long to try every change", .{ self.changes, plural(self.changes, "change", "changes"), self.random, plural(self.random, "one", "ones") }) else try std.fmt.allocPrint(allocator, "no smaller input in a complete pass of {d} {s} and {d} random {s}", .{ self.changes, plural(self.changes, "change", "changes"), self.random, plural(self.random, "one", "ones") })
                else
                    try std.fmt.allocPrint(allocator, "{d} smaller {s} got no verdict, so a smaller one may fail: {s}", .{ self.unjudged, plural(self.unjudged, "input", "inputs"), self.why }),
                .time => "stopped at the time limit; a longer --time may find a smaller one",
                .runs => try std.fmt.allocPrint(allocator, "stopped after {d} {s} (--runs); more may find a smaller one", .{ self.runs, plural(self.runs, "input", "inputs") }),
                .broken_off => try std.fmt.allocPrint(allocator, "the search ended before it was complete: {s}", .{self.why}),
                .interrupted => "interrupted; a complete search may find a smaller one",
            };
        }
    };

    fn remaining(self: *const Engine) u64 {
        return self.budget_ms -| (monotonicMilliseconds() - self.started_ms);
    }

    fn step(self: *Engine, arguments: []const []const u8) !ChildResult {
        const argv = try std.mem.concat(self.allocator, []const u8, &.{ &.{ self.executable, "raw", self.timeout }, arguments });
        const result = try runChild(self.allocator, argv, self.log_path, self.remaining() + self.grace_ms);
        self.timed_out = self.timed_out or result.timed_out;
        return result;
    }

    fn note(self: *Engine, comptime format: []const u8, arguments: anytype) !void {
        const log = native.fopen((try self.allocator.dupeSentinel(u8, self.log_path, 0)).ptr, "a+b") orelse return error.CannotCreateLog;
        defer _ = std.c.fclose(log);
        const text = try std.fmt.allocPrint(self.allocator, format, arguments);
        if (std.c.fwrite(text.ptr, 1, text.len, log) != text.len) return error.CannotWriteFile;
    }

    const Judged = union(enum) { passes, fails: InputFailure, unjudged: []const u8 };

    /// Run one input in a process of its own, and say how it failed. An engine
    /// that ends before it names the input says nothing about it.
    fn judgeAlone(self: *Engine, path: []const u8) !Judged {
        const offset = try logSize(self.log_path);
        const result = try self.step(&.{path});
        if (result.passed()) return .passes;
        const span: LogSpan = .{ .offset = offset, .length = (try logSize(self.log_path)) - offset };
        const log = try readFile(self.allocator, self.log_path, max_merge_len);
        const named = std.mem.indexOf(u8, log[@intCast(@min(offset, log.len))..], "Running: ") != null;
        const end = try ChildEnd.read(self.allocator, self.log_path, span, result);
        if (!named and !end.timed_out and !end.interrupted) return error.EngineDidNotRunTheInput;
        // Nothing is known about an input that got too little time or that
        // something outside stopped, so the search does not follow it.
        const kind = end.finding() orelse return .{ .unjudged = if (end.cause == .stopped) end.why(self.allocator) else "the host could not go on" };
        const rule = if (commandIs(kind, "trace_violation")) try self.brokenRule(path) else null;
        return .{ .fails = try failureOf(self.allocator, kind, logFacts(self.allocator, self.log_path, span), rule) };
    }

    /// The trace rule that this input breaks, which only a supervised worker
    /// writes down.
    fn brokenRule(self: *Engine, path: []const u8) !?[]const u8 {
        const allocator = self.allocator;
        const result_path = try std.fmt.allocPrint(allocator, "{s}.trace.json", .{self.log_path});
        defer std.Io.Dir.cwd().deleteFile(io(), result_path) catch {};
        const argv = [_][]const u8{ self.executable, "__quality-worker", path, result_path, "run", "detailed" };
        if (!(try runChild(allocator, &argv, self.log_path, self.remaining() + self.grace_ms)).passed()) return null;
        const bytes = readFile(allocator, result_path, max_json_len) catch return null;
        const wire = std.json.parseFromSliceLeaky(WorkerWire, allocator, bytes, .{ .allocate = .alloc_always }) catch return null;
        return suite_reasons.brokenTraceRule(allocator, wire.diagnostics);
    }

    /// A smaller input that fails as `path` does, `path` itself if none was
    /// found, or null if `path` does not fail. Whatever is returned failed in
    /// a process of its own. `search` says how far the search went.
    ///
    /// A smaller input can fail because of another bug. The shortest of those
    /// is kept aside in `other`, and the search goes on with the next one.
    fn minimizeInput(self: *Engine, path: []const u8, bytes: []const u8, staging: []const u8) !?[]const u8 {
        try self.note("CRASH_MIN: minimizing crash input: '{s}' ({d} bytes)\n", .{ path, bytes.len });
        const original = switch (try self.judgeAlone(path)) {
            .fails => |failure| failure,
            .passes => {
                try self.note("ERROR: the input {s} did not crash\n", .{path});
                return null;
            },
            .unjudged => |why| {
                if (wasInterrupted()) endInterrupted();
                try self.note("CRASH_MIN: no verdict: {s}\n", .{why});
                self.search.why = why;
                return null;
            },
        };
        self.failure = original;
        const shared_path = try std.fmt.allocPrint(self.allocator, "{s}{c}search.shared", .{ staging, std.fs.path.sep });
        const shared = try minimize.share(self.allocator, shared_path, true);
        defer minimize.unmap(shared);
        shared.left_runs = self.runs;
        const assignment = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ minimize.argument, shared_path });
        var best = path;
        var current = bytes;
        var round: usize = 0;
        while (true) : (round += 1) {
            shared.left_ms = self.remaining();
            shared.ended = 0;
            shared.running = 0;
            const offset = try logSize(self.log_path);
            const result = try self.step(&.{ assignment, best });
            self.search.changes = shared.changes;
            self.search.random = shared.random;
            self.search.runs = shared.runs;
            self.search.cut_short = minimize.leavesOut(current);
            self.search.ended = if (result.passed() and shared.how() == .whole_pass)
                .whole_pass
            else if (wasInterrupted())
                .interrupted
            else if (result.timed_out or self.remaining() == 0)
                .time
            else if (result.passed()) switch (shared.how()) {
                .time => .time,
                .runs => .runs,
                else => return error.EngineDidNotRunTheInput,
            } else .not_started;
            if (self.search.ended != .not_started) break;
            const span: LogSpan = .{ .offset = offset, .length = (try logSize(self.log_path)) - offset };
            const end = try ChildEnd.read(self.allocator, self.log_path, span, result);
            if (shared.running == 0) {
                // No candidate ended it. Whatever was found before stays.
                if (round == 0) return error.EngineDidNotRunTheInput;
                self.search.ended = .broken_off;
                self.search.why = end.why(self.allocator);
                break;
            }
            const buffer = try self.allocator.alloc(u8, current.len);
            const index: usize = @intCast(shared.index);
            const made = minimize.candidate(current, @intCast(shared.start), index, buffer) orelse return error.EngineDidNotRunTheInput;
            const found = try std.fmt.allocPrint(self.allocator, "{s}{c}smaller-{d}.bin", .{ staging, std.fs.path.sep, round });
            if (self.other) |other| if (other.len <= made.len) if (end.finding()) |kind| if (!commandIs(kind, "trace_violation")) {
                // Another reason, and a shorter input for one is kept already.
                const failure = try failureOf(self.allocator, kind, logFacts(self.allocator, self.log_path, span), null);
                if (!failure.eql(original)) {
                    try self.note("CRASH_MIN: {d} bytes fail for another reason ({s}); kept the input of {d} bytes\n", .{ made.len, failure.message, current.len });
                    shared.skip(made);
                    continue;
                }
            };
            // The search ran many inputs in one process, so its find may
            // depend on the ones before it.
            const judged: Judged = if (end.finding() == null) .{ .unjudged = end.why(self.allocator) } else judged: {
                try writeFile(self.allocator, found, made);
                break :judged self.judgeAlone(found) catch |err| if (err == error.EngineDidNotRunTheInput) .{ .unjudged = "its process did not run it" } else return err;
            };
            switch (judged) {
                .passes => {
                    try self.note("CRASH_MIN: {d} bytes failed in the search and not when run again; kept the input of {d} bytes\n", .{ made.len, current.len });
                    shared.skip(made);
                },
                .unjudged => |why| {
                    if (wasInterrupted()) continue;
                    try self.note("CRASH_MIN: no verdict on {d} bytes: {s}\n", .{ made.len, why });
                    self.search.unjudged += 1;
                    self.search.why = why;
                    shared.skip(null);
                },
                .fails => |failure| if (failure.eql(original)) {
                    shared.restart(minimize.continueAt(current, @intCast(shared.start), index, made));
                    self.search.unjudged = 0;
                    best = found;
                    current = made;
                    try self.note("CRASH_MIN: minimizing crash input: '{s}' ({d} bytes)\n", .{ best, current.len });
                    continue;
                } else {
                    try self.note("CRASH_MIN: {d} bytes fail for another reason ({s}); kept the input of {d} bytes\n", .{ made.len, failure.message, current.len });
                    shared.skip(made);
                    if (self.other == null or made.len < self.other.?.len) {
                        self.other = .{ .path = found, .len = made.len, .failure = failure };
                        continue;
                    }
                },
            }
            std.Io.Dir.cwd().deleteFile(io(), found) catch {};
        }
        try self.note("CRASH_MIN: {s}\n", .{try self.search.text(self.allocator)});
        return best;
    }

    /// Copy the inputs that add coverage, smallest first, into `output`.
    /// Returns why there is no result, or null.
    fn reduceCorpus(self: *Engine, input: []const u8, output: []const u8, control: []const u8) !?[]const u8 {
        const allocator = self.allocator;
        const files = try corpusFiles(allocator, input);
        if (files.len == 0) return null;
        var list: std.ArrayList(u8) = .empty;
        try list.print(allocator, "{d}\n0\n", .{files.len});
        for (files) |file| {
            // The control file has one name on each line.
            if (std.mem.indexOfAny(u8, file.path, "\r\n") != null) return try std.fmt.allocPrint(allocator, "the name of a corpus file has a line break in it: {s}", .{file.path});
            try list.print(allocator, "{s}\n", .{file.path});
        }
        try writeFile(allocator, control, list.items);
        // A step appends each file's coverage and ends early at a file that
        // fails; the next one goes on after it.
        var merge: MergeProgress = .{};
        while (true) {
            if (self.remaining() == 0) return "the time ran out before every input was measured";
            const result = try self.step(&.{ try std.fmt.allocPrint(allocator, "-merge_control_file={s}", .{control}), "-merge_inner=1" });
            if (result.timed_out) return "the time ran out before every input was measured";
            const before = merge.started;
            merge = try MergeProgress.parse(allocator, try readFile(allocator, control, max_merge_len));
            if (result.passed()) {
                if (merge.started != files.len) return "libFuzzer did not measure every input";
                break;
            }
            if (merge.started == before) return "libFuzzer could not start; its log says why";
            if (merge.started == files.len) break;
        }
        if (merge.failed == files.len) return "every input makes the target fail";
        if (merge.useful.len == 0) return "no input reached a coverage counter; build the target with `roc build --fuzz`";
        for (merge.useful) |index| {
            const bytes = try readFile(allocator, files[index].path, max_merge_len);
            var digest: [20]u8 = undefined;
            std.crypto.hash.Sha1.hash(bytes, &digest, .{});
            try writeFile(allocator, try std.fs.path.join(allocator, &.{ output, &std.fmt.bytesToHex(digest, .lower) }), bytes);
        }
        try self.note("MERGE: kept {d} of {d} inputs", .{ merge.useful.len, files.len });
        if (merge.failed != 0) try self.note("; left out {d} that make the target fail", .{merge.failed});
        try self.note("\n", .{});
        return null;
    }
};

/// The most a merge may write about a corpus, and the largest file in one.
const max_merge_len = 1 << 30;

const CorpusFile = struct { path: []const u8, size: u64 };

/// Every file below `input` that has bytes in it, smallest first.
fn corpusFiles(allocator: Allocator, input: []const u8) ![]CorpusFile {
    var files: std.ArrayList(CorpusFile) = .empty;
    var directory = try std.Io.Dir.cwd().openDir(io(), input, .{ .iterate = true });
    defer directory.close(io());
    var walker = try directory.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io())) |entry| {
        if (entry.kind == .directory) continue;
        const stat = directory.statFile(io(), entry.path, .{}) catch continue;
        if (stat.kind != .file or stat.size == 0) continue;
        try files.append(allocator, .{ .path = try std.fs.path.join(allocator, &.{ input, entry.path }), .size = stat.size });
    }
    std.mem.sort(CorpusFile, files.items, {}, struct {
        fn lessThan(_: void, a: CorpusFile, b: CorpusFile) bool {
            return if (a.size != b.size) a.size < b.size else std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lessThan);
    return files.items;
}

/// What libFuzzer has written to a merge control file. After the names come,
/// for each file, `STARTED index size` and then, unless the target failed,
/// `FT index feature...` with the features that no earlier file had.
const MergeProgress = struct {
    started: usize = 0,
    failed: usize = 0,
    useful: []const usize = &.{},

    fn parse(allocator: Allocator, text: []const u8) !MergeProgress {
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        const count = try std.fmt.parseUnsigned(usize, std.mem.trim(u8, lines.next() orelse return error.BadMergeControlFile, "\r"), 10);
        for (0..count + 1) |_| _ = lines.next() orelse return error.BadMergeControlFile;
        var result: MergeProgress = .{};
        var useful: std.ArrayList(usize) = .empty;
        var measured: usize = 0;
        while (lines.next()) |line| {
            var words = std.mem.tokenizeAny(u8, line, " \r");
            const marker = words.next() orelse continue;
            if (commandIs(marker, "STARTED")) result.started += 1;
            if (!commandIs(marker, "FT")) continue;
            const index = try std.fmt.parseUnsigned(usize, words.next() orelse return error.BadMergeControlFile, 10);
            if (index >= count) return error.BadMergeControlFile;
            measured += 1;
            if (words.next() != null) try useful.append(allocator, index);
        }
        if (result.started > count or measured > result.started) return error.BadMergeControlFile;
        result.failed = result.started - measured;
        result.useful = useful.items;
        return result;
    }
};

test "a merge keeps inputs with new coverage and counts the ones that fail" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names = "4\n0\n/a b/one\n/a b/STARTED 9\n/a b/three\n/a b/four\n";
    const nothing = try MergeProgress.parse(arena, names);
    try std.testing.expectEqual(@as(usize, 0), nothing.started);
    const all = try MergeProgress.parse(arena, names ++ "STARTED 0 1\nFT 0 7 9\nCOV 0 1\nSTARTED 1 2\nSTARTED 2 3\nFT 2\nCOV 2\nSTARTED 3 3\nFT 3 11\nCOV 3\n");
    try std.testing.expectEqual(@as(usize, 4), all.started);
    try std.testing.expectEqual(@as(usize, 1), all.failed);
    try std.testing.expectEqualSlices(usize, &.{ 0, 3 }, all.useful);
    try std.testing.expectError(error.BadMergeControlFile, MergeProgress.parse(arena, "2\n0\n/a\n"));
}

/// What `minimize` or `reduce-corpus` did, for its agent report.
const FindingRun = struct {
    command: []const u8,
    input: []const u8,
    output: []const u8,
    log_path: []const u8,
    original_len: usize,
    /// The size of the witness written, when one was.
    reduced_len: ?usize = null,
    /// Whether that replaced a file that was there.
    replaced: bool = false,
    timed_out: bool = false,
    search: Engine.Search = .{},
    exit: u8 = 0,
    error_message: ?[]const u8 = null,
    /// How the input fails, and a smaller input that fails in another way.
    failure: ?InputFailure = null,
    other: ?OtherFailure = null,
};

fn countFiles(path: []const u8) usize {
    var dir = std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true }) catch return 0;
    defer dir.close(io());
    var it = dir.iterate();
    var n: usize = 0;
    while (it.next(io()) catch null) |entry| {
        if (entry.kind == .file) n += 1;
    }
    return n;
}

fn printFindingRun(allocator: Allocator, run: FindingRun) void {
    var doc = agent.Doc.init(allocator);
    const target = current_target;
    const facts = logFacts(allocator, run.log_path, .{ .offset = 0, .length = logSize(run.log_path) catch 0 });
    doc.p("# roc-star {s}: {s}\n", .{ run.command, target });
    const minimizing = commandIs(run.command, "minimize");
    if (!minimizing) {
        if (run.exit == 0) {
            doc.p("verdict: merged (exit 0): {d} inputs of {s} kept in {s}\n", .{ countFiles(run.output), run.input, run.output });
        } else doc.p("verdict: failed (exit 1): {s}\n", .{run.error_message orelse "see the log"});
    } else if (run.reduced_len) |len| {
        const done = if (run.search.complete()) "minimized" else "partly minimized";
        const why = run.search.text(allocator) catch "";
        if (len == run.original_len) {
            doc.p("verdict: {s} (exit {d}): {s} is a copy of {s} ({d} bytes); {s}\n", .{ done, run.exit, run.output, run.input, len, why });
        } else doc.p("verdict: {s} (exit {d}): {s} ({d} bytes) -> {s} ({d} bytes); {s}\n", .{ done, run.exit, run.input, run.original_len, run.output, len, why });
    } else {
        doc.p("verdict: failed (exit 1): {s}\n", .{run.error_message orelse "the input could not be minimized"});
    }

    doc.section("Findings");
    if (minimizing and run.reduced_len != null) {
        doc.raw("### 1. the minimized input still fails\n");
        doc.raw("- message: ");
        doc.block("", if (run.failure) |failure| failure.message else "not in the minimizer's log; the replay below prints it", 1, 1500);
        agentInput(&doc, allocator, "witness", run.output);
        if (run.replaced) doc.raw("- it replaced an earlier file of that name\n");
        doc.p("- reproduce: `{s}`\n", .{agentCommand(allocator, target, concat(allocator, &.{ "replay", run.output }, concat(allocator, budgetArguments(allocator), &.{agent.flag})))});
        if (run.other) |other| {
            doc.raw("### 2. a smaller input fails for another reason\n- message: ");
            doc.block("", other.failure.message, 1, 1500);
            agentInput(&doc, allocator, "witness", other.path);
            doc.p("- reproduce: `{s}`\n", .{agentCommand(allocator, target, concat(allocator, &.{ "replay", other.path }, concat(allocator, budgetArguments(allocator), &.{agent.flag})))});
        }
    } else if (run.exit != 0) {
        doc.raw("### 1. no result\n");
        if (run.error_message) |message| {
            doc.raw("- message: ");
            doc.block("", message, 1, 1500);
        }
        agentMessages(&doc, facts);
    } else doc.raw("none\n");

    doc.section("Limits");
    if (minimizing and run.reduced_len != null) {
        doc.raw("- whether two inputs fail for the same reason is a guess where the program's own message says it: numbers, quoted text and bracketed values are not compared\n");
    } else doc.raw("none\n");

    doc.section("Next commands");
    doc.p("- re-run: `{s}`\n", .{rerunCommand(allocator, target)});
    doc.p("- no JSON report for {s}; the libFuzzer log: `{s}`\n", .{ run.command, run.log_path });
    doc.emit();
}

/// Returns false for help, advanced libFuzzer modes, and the exploration worker.
/// Handled commands terminate the process after the durable report is complete.
pub fn dispatch(argc: usize, argv: [*][*:0]u8, target_name: []const u8, adapter: Adapter) bool {
    const command = if (argc > 1) std.mem.span(argv[1]) else "run";
    if (commandIs(command, "__quality-explore")) {
        if (argc < 3) fail("invalid exploration protocol");
        attachHealth(std.mem.span(argv[2])) catch |err| failError(err);
        return false;
    }
    if (commandIs(command, "raw") or commandIs(command, "--help") or commandIs(command, "-h") or commandIs(command, "help") or (std.mem.startsWith(u8, command, "-") and !std.mem.startsWith(u8, command, "--"))) return false;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    if (commandIs(command, "__quality-worker")) worker(allocator, argc, argv, adapter);
    if (commandIs(command, "__quality-prepare")) prepareWorker(allocator, argc, argv, adapter);
    if (commandIs(command, "__quality-goals")) goalsWorker(allocator, argc, argv, adapter);
    const executable = std.process.executablePathAlloc(io(), allocator) catch |err| failError(err);
    supervisor_executable = executable;
    current_target = target_name;
    current_paired_target = if (adapter.paired_target) |get_paired| get_paired(allocator) catch "" else "";
    {
        const args = allocator.alloc([]const u8, argc -| 1) catch |err| failError(err);
        for (args, 1..) |*arg, i| arg.* = std.mem.span(argv[i]);
        invocation = if (from_recording) |source| source.invocation else args;
    }
    installInterrupt();
    if (commandIs(command, "retain")) finish(retain(allocator, argc, argv, executable));
    if (commandIs(command, "examples")) {
        if (argc != 2) fail("examples takes no arguments");
        const report_dir = createReportDirectory(allocator, null) catch |err| failError(err);
        const log_path = std.fs.path.join(allocator, &.{ report_dir, "run.log" }) catch |err| failError(err);
        const prepared = prepareSupervised(allocator, executable, report_dir, log_path, 10_000) catch |err| {
            const report = Report{ .target = target_name, .host_target = hostTarget(), .profile = "default", .command = "examples", .outcome = "infrastructure_error", .baseline_path = baselinePath(allocator, target_name, null) catch "", .error_message = @errorName(err) };
            saveReport(allocator, report, report_dir) catch {};
            failError(err);
        };
        if (commandIs(prepared.evidence.status, "failed")) {
            const report = Report{ .target = target_name, .host_target = hostTarget(), .profile = "default", .command = "examples", .outcome = "infrastructure_error", .baseline_path = baselinePath(allocator, target_name, null) catch "", .error_message = prepared.evidence.error_message, .preparation = prepared.evidence };
            saveReport(allocator, report, report_dir) catch {};
            std.c._exit(2);
        }
        const examples = prepared.examples;
        for (examples) |example| {
            writeFd(1, example.name);
            writeFd(1, "\trevision ");
            writeFd(1, example.revision);
            writeFd(1, "\tSHA-256 ");
            writeFd(1, hash(allocator, example.bytes) catch |err| failError(err));
            writeFd(1, "\n");
        }
        std.c._exit(0);
    }
    var options = parseOptions(allocator, argc, argv) catch |err| failError(err);
    options.require_budget_exceeded = require_budget_exceeded;
    recorded_memory_limit = options.memory_limit;
    if (commandIs(command, "minimize") or commandIs(command, "reduce-corpus")) finish(findingCommand(allocator, executable, options));
    if (commandIs(options.command, "run") or commandIs(options.command, "check") or commandIs(options.command, "accept") or commandIs(options.command, "explore")) finish(checkAndExplore(allocator, executable, target_name, options, adapter));
    if (commandIs(options.command, "replay") or commandIs(options.command, "measure") or commandIs(options.command, "show")) finish(runInputCommand(allocator, executable, target_name, options, adapter));
    return false;
}

test "baseline filenames use declared target and explicit override" {
    const allocator = std.testing.allocator;
    const default = try baselinePath(allocator, "my_target", null);
    defer allocator.free(default);
    try std.testing.expectEqualStrings("my_target_baseline.json", default);
    const explicit = try baselinePath(allocator, "ignored", "profiles/accepted.json");
    defer allocator.free(explicit);
    try std.testing.expectEqualStrings("profiles/accepted.json", explicit);
    try std.testing.expectError(error.InvalidTargetNameForBaseline, baselinePath(allocator, "", null));
}

test "every target name has a baseline file name of its own that every system accepts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "is it ok?", "is it ok%3F_baseline.json" },
        .{ "a <b>", "a %3Cb%3E_baseline.json" },
        .{ "say \"hi\"", "say %22hi%22_baseline.json" },
        .{ "encode/decode", "encode%2Fdecode_baseline.json" },
        .{ "json: round trip", "json%3A round trip_baseline.json" },
        .{ "../target", "..%2Ftarget_baseline.json" },
        // Names that had a usable file name keep it.
        .{ "parser-roundtrip", "parser-roundtrip_baseline.json" },
        .{ "50% full, caf\u{e9} (a & b)", "50% full, caf\u{e9} (a & b)_baseline.json" },
        // The name of another target's file is not that target's.
        .{ "is it ok%3F", "is it ok%253F_baseline.json" },
    }) |case| try std.testing.expectEqualStrings(case[1], try baselinePath(arena, case[0], null));
    var long: [202]u8 = undefined;
    for (&long, 0..) |*byte, i| byte.* = "\u{e9}/a"[if (i < 200) i % 3 else 3];
    const first = try baselinePath(arena, &long, null);
    long[201] = 'b';
    const second = try baselinePath(arena, &long, null);
    try std.testing.expect(first.len <= 255 and std.unicode.utf8ValidateSlice(first));
    try std.testing.expect(!std.mem.eql(u8, first, second));
}

fn testRegions(allocator: Allocator, stats: []const u8) !std.json.Value {
    const text = try std.fmt.allocPrint(allocator, "[{{\"id\":1,\"parent_id\":0,\"name\":\"$property\",\"occurrence\":1,\"complete\":true,\"stats\":{s}}}]", .{stats});
    return (try std.json.parseFromSlice(std.json.Value, allocator, text, .{})).value;
}

test "baselines are ceilings: lower values improve, higher ones exceed, deallocs follow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const base = "{\"allocs\":2,\"reallocs\":1,\"deallocs\":2,\"requested_bytes\":16,\"entry_live_allocs\":1,\"entry_live_bytes\":8,\"exit_live_allocs\":1,\"exit_live_bytes\":8,\"peak_live_bytes\":24}";
    const example = BaselineExample{ .name = "empty", .revision = "1", .input_sha256 = "abc", .observations = try testRegions(allocator, base) };
    const entry = BaselineEntry{ .host_target = "arm64mac", .profile = "default", .metric_version = metric_version, .examples = &.{example} };
    const same = try compareEntries(allocator, entry, entry);
    try std.testing.expectEqualStrings("matched", same.status());

    var observed_examples = [_]BaselineExample{example};
    var observed = entry;
    observed.examples = &observed_examples;
    // Key order is not evidence.
    observed_examples[0].observations = try testRegions(allocator, "{\"peak_live_bytes\":24,\"exit_live_bytes\":8,\"exit_live_allocs\":1,\"entry_live_bytes\":8,\"entry_live_allocs\":1,\"requested_bytes\":16,\"deallocs\":2,\"reallocs\":1,\"allocs\":2}");
    try std.testing.expectEqualStrings("matched", (try compareEntries(allocator, entry, observed)).status());

    observed_examples[0].observations = try testRegions(allocator, "{\"allocs\":1,\"reallocs\":1,\"deallocs\":1,\"requested_bytes\":8,\"entry_live_allocs\":1,\"entry_live_bytes\":8,\"exit_live_allocs\":1,\"exit_live_bytes\":8,\"peak_live_bytes\":24}");
    const lower = try compareEntries(allocator, entry, observed);
    try std.testing.expectEqualStrings("improved", lower.status());
    // deallocs fell too, but it is not compared.
    try std.testing.expectEqual(@as(usize, 2), lower.improved.len);
    try std.testing.expectEqualStrings("allocs", lower.improved[0].statistic);
    try std.testing.expectEqual(@as(u64, 2), lower.improved[0].accepted);
    try std.testing.expectEqual(@as(u64, 1), lower.improved[0].observed);
    try std.testing.expectEqualStrings("requested_bytes", lower.improved[1].statistic);

    // Freeing memory the region was given raises deallocs and lowers what is
    // live at exit: an improvement, not a regression.
    observed_examples[0].observations = try testRegions(allocator, "{\"allocs\":2,\"reallocs\":1,\"deallocs\":3,\"requested_bytes\":16,\"entry_live_allocs\":1,\"entry_live_bytes\":8,\"exit_live_allocs\":0,\"exit_live_bytes\":0,\"peak_live_bytes\":24}");
    const freed = try compareEntries(allocator, entry, observed);
    try std.testing.expectEqualStrings("improved", freed.status());
    try std.testing.expectEqual(@as(usize, 0), freed.exceeded.len);

    observed_examples[0].observations = try testRegions(allocator, "{\"allocs\":1,\"reallocs\":1,\"deallocs\":1,\"requested_bytes\":16,\"entry_live_allocs\":1,\"entry_live_bytes\":8,\"exit_live_allocs\":1,\"exit_live_bytes\":8,\"peak_live_bytes\":32}");
    const mixed = try compareEntries(allocator, entry, observed);
    try std.testing.expectEqualStrings("exceeded", mixed.status());
    try std.testing.expectEqual(@as(usize, 1), mixed.exceeded.len);
    try std.testing.expectEqualStrings("peak_live_bytes", mixed.exceeded[0].statistic);
    try std.testing.expectEqualStrings("$property", mixed.exceeded[0].region);
    try std.testing.expectEqual(@as(usize, 1), mixed.improved.len);
}

test "a changed input, revision, region inventory or metric version needs acceptance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const base = "{\"allocs\":2,\"reallocs\":0,\"deallocs\":2,\"requested_bytes\":16,\"entry_live_allocs\":0,\"entry_live_bytes\":0,\"exit_live_allocs\":0,\"exit_live_bytes\":0,\"peak_live_bytes\":16}";
    const example = BaselineExample{ .name = "empty", .revision = "1", .input_sha256 = "abc", .observations = try testRegions(allocator, base) };
    const entry = BaselineEntry{ .host_target = "arm64mac", .profile = "default", .metric_version = metric_version, .examples = &.{example} };
    var observed_examples = [_]BaselineExample{example};
    var observed = entry;
    observed.examples = &observed_examples;
    const cases = .{
        .{ "revision", BaselineExample{ .name = "empty", .revision = "2", .input_sha256 = "abc", .observations = example.observations } },
        .{ "input", BaselineExample{ .name = "empty", .revision = "1", .input_sha256 = "def", .observations = example.observations } },
        .{ "regions", BaselineExample{ .name = "empty", .revision = "1", .input_sha256 = "abc", .observations = (try std.json.parseFromSlice(std.json.Value, allocator, "[]", .{})).value } },
    };
    inline for (cases) |case| {
        observed_examples[0] = case[1];
        const comparison = try compareEntries(allocator, entry, observed);
        try std.testing.expectEqualStrings("changed", comparison.status());
        try std.testing.expectEqualStrings(case[0], comparison.changed_examples[0].reason);
    }
    // A higher value in a changed example is no regression: its ceiling describes another input.
    observed_examples[0] = .{ .name = "empty", .revision = "2", .input_sha256 = "abc", .observations = try testRegions(allocator, "{\"allocs\":9,\"reallocs\":0,\"deallocs\":9,\"requested_bytes\":16,\"entry_live_allocs\":0,\"entry_live_bytes\":0,\"exit_live_allocs\":0,\"exit_live_bytes\":0,\"peak_live_bytes\":16}") };
    try std.testing.expectEqual(@as(usize, 0), (try compareEntries(allocator, entry, observed)).exceeded.len);
    observed_examples[0] = example;
    observed.metric_version = "other";
    try std.testing.expectEqualStrings("metric_version", (try compareEntries(allocator, entry, observed)).changed_examples[0].reason);
    observed = entry;
    observed.examples = &.{};
    try std.testing.expectEqualStrings("removed", (try compareEntries(allocator, entry, observed)).changed_examples[0].reason);
    const added = try compareEntries(allocator, observed, entry);
    try std.testing.expectEqualStrings("new", added.changed_examples[0].reason);
}

test "accept replaces only the relevant host and profile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const a = BaselineEntry{ .host_target = "arm64mac", .profile = "default", .metric_version = metric_version, .examples = &.{} };
    const b = BaselineEntry{ .host_target = "x64musl", .profile = "default", .metric_version = metric_version, .examples = &.{} };
    const c = BaselineEntry{ .host_target = "arm64mac", .profile = "optimised", .metric_version = metric_version, .examples = &.{} };
    const prior = Baseline{ .format = baseline_format, .target = "test", .entries = &.{ a, b, c } };
    const replacement = BaselineEntry{ .host_target = "arm64mac", .profile = "default", .metric_version = "new", .examples = &.{} };
    const result = try replaceEntry(allocator, prior, "test", replacement);
    try std.testing.expectEqual(@as(usize, 3), result.entries.len);
    try std.testing.expectEqualStrings("new", result.entries[0].metric_version);
    try std.testing.expectEqualStrings("x64musl", result.entries[1].host_target);
    try std.testing.expectEqualStrings("optimised", result.entries[2].profile);
}

test "duplicate declared examples fail before execution" {
    const a = Example{ .name = "same", .revision = "1", .bytes = &.{} };
    try std.testing.expectError(error.DuplicateExampleName, validateExamples(&.{ a, a }));
}

test "atomic rename failure leaves an existing destination intact" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const destination = try std.fs.path.join(allocator, &.{ root, "accepted" });
    defer allocator.free(destination);
    try std.Io.Dir.createDirPath(.cwd(), io(), destination);
    const marker = try std.fs.path.join(allocator, &.{ destination, "prior" });
    defer allocator.free(marker);
    try writeFile(allocator, marker, "original accepted bytes");
    if (atomicWrite(allocator, destination, "replacement bytes")) |_| {
        return error.ExpectedRenameFailure;
    } else |_| {}
    const preserved = try readFile(allocator, marker, 1024);
    defer allocator.free(preserved);
    try std.testing.expectEqualStrings("original accepted bytes", preserved);
    var directory = try std.Io.Dir.cwd().openDir(io(), root, .{ .iterate = true });
    defer directory.close(io());
    var iterator = directory.iterate();
    while (try iterator.next(io())) |entry| try std.testing.expect(std.mem.indexOf(u8, entry.name, ".tmp-") == null);
}

test "missing transport versions and incomplete statistics never pass acceptance" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.MissingField, std.json.parseFromSlice(Baseline, allocator, "{\"target\":\"test\",\"entries\":[]}", .{}));
    try std.testing.expectError(error.MissingField, std.json.parseFromSlice(WorkerWire, allocator, "{\"accepted\":true,\"metric_valid\":true,\"trace_rules_passed\":true,\"capture_complete\":true,\"observations\":[]}", .{}));
    const incomplete = try std.json.parseFromSlice(std.json.Value, allocator, "[{\"complete\":true}]", .{});
    defer incomplete.deinit();
    const wire = WorkerWire{ .format = worker_format, .metric_version = metric_version, .accepted = true, .metric_valid = true, .trace_rules_passed = true, .capture_complete = true, .observations = incomplete.value };
    try std.testing.expect(!wireValid(wire));
}

test "campaign grace respects an explicitly increased invocation deadline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var arguments = [_][*:0]u8{ @constCast("TARGET".ptr), @constCast("run".ptr), @constCast("--timeout=30".ptr) };
    const options = try parseOptions(arena.allocator(), arguments.len, &arguments);
    try std.testing.expectEqual(@as(u64, 30_000), options.timeout_ms);
    try std.testing.expectEqual(@as(?u64, 95_000), options.campaign_deadline_ms);
}

test "the goal summary names each goal once and reads well at any size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqualStrings("", try goalSummary(allocator, .{ .status = "none_declared" }));
    const witness = GoalWitness{ .source = "example", .example = "empty", .input_path = "r/example-0.bin", .input_sha256 = "", .input_length = 0 };
    const one = try goalSummary(allocator, .{ .status = "reached", .required = true, .declared = 1, .reached = 1, .inventory = &.{.{ .name = "parsed", .reached = true, .inputs = 2, .first = witness }} });
    try std.testing.expectEqualStrings("\n## Goals\n\nReached 1 of 1 declared goal.\n\n| Reached goal | Kept inputs | First reached by | Witness |\n| --- | ---: | --- | --- |\n| parsed | 2 | example empty | `r/example-0.bin` |\n", one);
    for ([_]usize{ 11, 73 }) |count| {
        var inventory: std.ArrayList(GoalReport) = .empty;
        var unreached: std.ArrayList([]const u8) = .empty;
        for (0..count) |index| {
            const name = try std.fmt.allocPrint(allocator, "goal <{d}>", .{index});
            // Every third goal is reached, by exploration from the corpus or the search.
            if (index % 3 == 0) {
                try inventory.append(allocator, .{ .name = name, .reached = true, .inputs = index + 1, .first = .{ .source = if (index % 2 == 0) "corpus" else "exploration", .attempt = index + 1, .input_path = null, .input_sha256 = "", .input_length = 1 } });
            } else {
                try inventory.append(allocator, .{ .name = name });
                try unreached.append(allocator, name);
            }
        }
        const reached = count - unreached.items.len;
        const text = try goalSummary(allocator, .{ .status = "unreached", .required = true, .declared = count, .reached = reached, .unreached = unreached.items, .inventory = inventory.items });
        try std.testing.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(allocator, "Reached {d} of {d} declared goals. A campaign", .{ reached, count })) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, try std.fmt.allocPrint(allocator, "Never reached ({d}):\n\n- goal <1>\n", .{unreached.items.len})) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "| goal <0> | 1 | corpus input 1 | not saved |\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "| goal <3> | 4 | exploration input 4 | not saved |\n") != null);
        for (0..count) |index| {
            const needle = try std.fmt.allocPrint(allocator, "goal <{d}>", .{index});
            var occurrences: usize = 0;
            var at: usize = 0;
            // Count whole names only: "goal <1>" must not match "goal <10>".
            while (std.mem.indexOfPos(u8, text, at, needle)) |found| : (at = found + needle.len) occurrences += 1;
            try std.testing.expectEqual(@as(usize, 1), occurrences);
        }
        // One table row per reached goal, after a two-line header.
        try std.testing.expectEqual(reached + 2, std.mem.count(u8, text, "\n|"));
    }
    const none = try goalSummary(allocator, .{ .status = "unreached", .required = false, .declared = 2, .reached = 0, .unreached = &.{ "a|b", "c" }, .inventory = &.{ .{ .name = "a|b" }, .{ .name = "c" } } });
    try std.testing.expectEqualStrings("\n## Goals\n\nReached 0 of 2 declared goals. Unreached goals do not change this outcome.\n\nNever reached (2):\n\n- a\\|b\n- c\n", none);
}

test "only the extended health file carries a shared region reservoir" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const allocator = std.testing.allocator;
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const plain_path = try std.fs.path.join(allocator, &.{ root, "plain.shared" });
    defer allocator.free(plain_path);
    const suite_path = try std.fs.path.join(allocator, &.{ root, "suite.shared" });
    defer allocator.free(suite_path);

    const plain = try mapHealth(allocator, plain_path, .ordinary);
    defer plain.unmap();
    const plain_worker = try mapHealth(allocator, plain_path, .attach);
    defer plain_worker.unmap();
    try std.testing.expect(plain.regions == null);
    try std.testing.expect(plain_worker.regions == null);

    const suite = try mapHealth(allocator, suite_path, .with_regions);
    defer suite.unmap();
    const suite_worker = try mapHealth(allocator, suite_path, .attach);
    defer suite_worker.unmap();
    suite_worker.regions.?.accepted_inputs = 17;
    try std.testing.expectEqual(@as(u64, 17), suite.regions.?.accepted_inputs);
}

test "decode rejection statuses increment decode_rejected without conflating property_reject" {
    var health: Health = .{};
    worker_health = &health;
    defer worker_health = null;

    healthFinishStatus(0);
    healthFinishStatus(1);
    healthFinishStatus(2);
    healthFinishStatus(3);
    healthFinishStatus(4);

    try std.testing.expectEqual(@as(u64, 1), health.accepted);
    try std.testing.expectEqual(@as(u64, 4), health.rejected);
    try std.testing.expectEqual(@as(u64, 3), health.decode_rejected);
    try std.testing.expectEqual(RejectReason.decode_malformed, RejectReason.fromStatus(1));
    try std.testing.expectEqual(RejectReason.property_reject, RejectReason.fromStatus(2));
    try std.testing.expectEqual(RejectReason.decode_budget, RejectReason.fromStatus(3));
    try std.testing.expectEqual(RejectReason.decode_version, RejectReason.fromStatus(4));
}

test "classifyFinding distinguishes trace violation from invalid observation" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const allocator = std.testing.allocator;
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const log_path = try std.fs.path.join(allocator, &.{ root, "run.log" });
    defer allocator.free(log_path);

    const trace_msg = "[roc-star trace violation] trace rule failed\n";
    try writeFile(allocator, log_path, trace_msg);
    const trace_kind = try classifyFinding(allocator, log_path, .{ .offset = 0, .length = trace_msg.len }, .{ .exit_code = 77 });
    try std.testing.expectEqualStrings("trace_violation", trace_kind.?);

    const obs_msg = "[roc-star observation failure] invalid metrics or unfinished region\n";
    try writeFile(allocator, log_path, obs_msg);
    const obs_kind = try classifyFinding(allocator, log_path, .{ .offset = 0, .length = obs_msg.len }, .{ .exit_code = 77 });
    try std.testing.expectEqualStrings("invalid_observation", obs_kind.?);
}

test "parseModelSnapshot validates header, bounds, and phases" {
    var buf: [256]u8 = undefined;
    const state = "{\"count\":2}";
    const event = "StepA";
    const trace = "Init\nStepA";
    @memcpy(buf[0..4], "MSNP");
    buf[4] = 4; // walk_step
    std.mem.writeInt(u32, buf[5..9], 7, .little);
    std.mem.writeInt(u32, buf[9..13], state.len, .little);
    std.mem.writeInt(u32, buf[13..17], event.len, .little);
    std.mem.writeInt(u32, buf[17..21], trace.len, .little);
    var pos: usize = 21;
    @memcpy(buf[pos .. pos + state.len], state);
    pos += state.len;
    @memcpy(buf[pos .. pos + event.len], event);
    pos += event.len;
    @memcpy(buf[pos .. pos + trace.len], trace);
    pos += trace.len;

    const snap = parseModelSnapshot(buf[0..pos]).?;
    try std.testing.expectEqual(@as(u8, 4), snap.phase);
    try std.testing.expectEqualStrings("walk_step", snap.phaseName());
    try std.testing.expectEqual(@as(u32, 7), snap.depth);
    try std.testing.expectEqualStrings(state, snap.state);
    try std.testing.expectEqualStrings(event, snap.event);
    try std.testing.expectEqualStrings(trace, snap.trace);

    // Reject bad magic, truncated buffer, or oversized length.
    var bad: [256]u8 = buf;
    bad[0] = 'X';
    try std.testing.expect(parseModelSnapshot(bad[0..pos]) == null);
    try std.testing.expect(parseModelSnapshot(buf[0..20]) == null);
    try std.testing.expect(parseModelSnapshot(buf[0 .. pos - 1]) == null);
    var huge: [21]u8 = buf[0..21].*;
    std.mem.writeInt(u32, huge[9..13], 8193, .little);
    try std.testing.expect(parseModelSnapshot(&huge) == null);
}

test "per-rule model_outside tally and unmatched goal typo detection" {
    var health: Health = .{};
    worker_health = &health;
    defer worker_health = null;

    healthModel(24, 3);
    healthModel(27, 2);
    healthModel(27, 2);
    healthModel(27, 63);
    healthModel(27, 64); // clamped/ignored outside 0..63 safely
    try std.testing.expectEqual(@as(u64, 3), health.model_mode);
    try std.testing.expectEqual(@as(u64, 2), health.model_outside_rules[2]);
    try std.testing.expectEqual(@as(u64, 1), health.model_outside_rules[63]);

    healthUnmatchedMark("parse");
    healthUnmatchedMark("parse"); // deduped
    healthUnmatchedMark("far_away");
    try std.testing.expectEqual(@as(u64, 2), health.unmatched_mark_count);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ex_diag: ExplorationDiagnostics = .{
        .unmatched_marks = try a.dupe([]const u8, &.{ "parse", "far_away" }),
    };
    const cands = collectGoalCandidates(a, .{ .target = "t", .host_target = "h", .profile = "p", .command = "run", .outcome = "inconclusive", .baseline_path = "b" }, .{ .exploration = ex_diag });
    const typo = suggestGoalTypo("parsed", cands).?;
    try std.testing.expectEqualStrings("parse", typo.candidate);
    try std.testing.expectEqual(@as(usize, 1), typo.distance);
    try std.testing.expect(suggestGoalTypo("completely_unrelated_goal", cands) == null);
}

test "formatAgentReport renders decode_failed, drift, breadcrumbs, 3-way rejects, outside rule, and plateau" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    const report_dir = try std.fs.path.join(a, &.{ root, "rep" });
    try std.Io.Dir.createDirPath(.cwd(), io(), report_dir);
    try writeFile(a, try std.fs.path.join(a, &.{ report_dir, "run.log" }), "");
    try writeFile(a, try std.fs.path.join(a, &.{ report_dir, "ex0.bin" }), "abc");

    const trace_json = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"regions":[{"id":1,"name":"$property"}],"rules":[{"scope_id":1,"kind":"Forbidden","a":"panic","observed_a":1,"passed":false}],"events":[{"kind":"mark","name":"panic"}]}
    , .{ .allocate = .alloc_always });
    const report = Report{
        .target = "prop",
        .host_target = "arm64mac",
        .profile = "default",
        .command = "run",
        .outcome = "finding",
        .baseline_path = "b.json",
        .baseline_status = "matched",
        .examples = &.{.{
            .name = "bad_ver",
            .revision = "1",
            .input_path = try std.fs.path.join(a, &.{ report_dir, "ex0.bin" }),
            .input_sha256 = "0000",
            .outcome = "rejected",
            .termination = .{ .exit_code = 1 },
            .finding_kind = "trace_violation",
            .trace_rules_passed = false,
            .diagnostics = trace_json,
        }},
        .exploration = .{
            .status = "passed",
            .attempted = 100,
            .accepted = 5,
            .rejected = 95,
        },
        .goals = .{
            .status = "unreached",
            .required = true,
            .declared = 1,
            .reached = 0,
            .unreached = &.{"parsed"},
        },
    };
    var diag: ReportDiagnostics = .{
        .examples = try a.dupe(ExampleDiagnostics, &.{.{
            .reject_reason = .decode_version,
            .shown_mismatch = .{
                .example = "bad_ver",
                .expected_sha256 = "aaaa",
                .actual_sha256 = "bbbb",
                .shown_text = "Shown(42)",
            },
            .walk_snapshot = .{
                .phase = 4,
                .depth = 3,
                .state = "{ x: 3 }",
                .event = "Inc",
                .trace = "Inc\nInc\nInc",
            },
        }}),
        .exploration = .{
            .decode_rejected = 10,
            .property_rejected = 25,
            .model_outside = 60,
            .model_mode = 3,
            .elapsed_ms = 1000,
            .last_new_edge_ms = 200,
            .unmatched_marks = try a.dupe([]const u8, &.{"parse"}),
        },
    };
    diag.exploration.model_outside_rules[4] = 48;

    const md = try formatAgentReport(a, report, report_dir, diag);
    try std.testing.expect(std.mem.indexOf(u8, md, "saved_example_drift") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "high_rejection_rate") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "model_outside_storm") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "decode_failed (decode_version)") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "decode 10, property 25, model_outside 60") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "walk crash snapshot (phase `walk_step`, depth 3)") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "failed trace rule (Forbidden)") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "possible typo for `parsed`: observed unmatched mark/region `parse`") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "coverage plateau: no new edges/features after 200 ms of 1000 ms elapsed") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "always` rule #4 rejected 48 of 60") != null);
}

test "a walk among more events than a byte can choose says which are left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var health: Health = .{};
    worker_health = &health;
    defer worker_health = null;
    healthWalkChoices(400);
    healthWalkChoices(257);
    try std.testing.expectEqual(@as(u64, 400), health.walk_events_listed);

    try std.testing.expect(try walkLimit(a, .{}) == null);
    try std.testing.expect(try walkLimit(a, .{ .exploration = .{ .walk_events_listed = 256 } }) == null);
    // The examples and the exploration are separate workers; either may tell.
    const limit = (try walkLimit(a, .{ .examples = &.{.{ .walk_events_listed = 400 }}, .exploration = .{ .walk_events_listed = 257 } })).?;
    try std.testing.expect(std.mem.indexOf(u8, limit, "enables 400 events") != null);
}

test "a check without a recorded input has checked nothing" {
    const checked = Report{ .target = "t", .host_target = "h", .profile = "p", .command = "check", .outcome = "passed", .baseline_path = "b" };
    try std.testing.expect(checkedNothing(checked));
    // These commands had an input of their own, or a failure to report.
    var other = checked;
    for ([_][]const u8{ "replay", "run", "explore" }) |command| {
        other.command = command;
        try std.testing.expect(!checkedNothing(other));
    }
    other = checked;
    other.outcome = "finding";
    try std.testing.expect(!checkedNothing(other));
}

test "nothing to check is neither passed nor inconclusive in any output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var report = Report{ .target = "stack", .host_target = "h", .profile = "p", .command = "check", .baseline_path = "b" };
    const targets = [_]verdicts.Nothing{ .{ .target = "stack", .reason = no_example }, .{ .target = "sort", .reason = "This is a bench workload" } };
    try reportNothing(a, &report, &targets);
    try std.testing.expectEqual(verdicts.nothing_exit, outcomeExit(report.outcome));
    for ([_][]const u8{ try verdicts.formatNothing(a, emptyOf(report), &targets), try formatAgentReport(a, report, "dir", .{}), try json(a, report) }) |said| {
        for ([_][]const u8{ "stack", "sort", "bench workload", "add an example" }) |wanted| try std.testing.expect(std.mem.indexOf(u8, said, wanted) != null);
        for ([_][]const u8{ "outcome\":\"passed", ": passed", "verified", "inconclusive", "trust: full" }) |wrong| try std.testing.expect(std.mem.indexOf(u8, said, wrong) == null);
    }

    // Only a trace target alone has its own words, and only their first line.
    defer recorded_input = false;
    for ([_]bool{ false, true }, [_][]const u8{ "NIL targets to check", "No recording to replay" }, [_][]const u8{ "No recording to replay", "NIL targets" }) |recorded, wanted, wrong| {
        recorded_input = recorded;
        report.nothing_to_check = &targets;
        try std.testing.expectEqual(.targets, emptyOf(report));
        try reportNothing(a, &report, &.{.{ .target = "orders", .reason = if (recorded) no_recording else no_example }});
        for ([_][]const u8{ try verdicts.formatNothing(a, emptyOf(report), report.nothing_to_check), try formatAgentReport(a, report, "dir", .{}) }) |said| {
            try std.testing.expect(std.mem.indexOf(u8, said, wanted) != null);
            try std.testing.expect(std.mem.indexOf(u8, said, wrong) == null);
        }
    }
    try std.testing.expectEqualStrings("NIL to check: stack, sort\n", try verdicts.formatUnchecked(a, &targets));
    try std.testing.expectEqualStrings("", try verdicts.formatUnchecked(a, &.{}));
}
