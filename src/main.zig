//! Native adapter for the self-contained roc-star executable.

const std = @import("std");
const native = @import("native.zig");
const abi = @import("roc_platform_abi.zig");
const observation = @import("observation.zig");
const memory_limit = @import("memory_limit.zig");
const time_limit = @import("time_limit.zig");
const supervision = @import("supervision.zig");
const quality = @import("quality_runner.zig");
const commands = @import("commands.zig");
const verdicts = @import("verdict.zig");
const recorded_commands = @import("recorded_commands.zig");
const bookkeeping = @import("allocation_bookkeeping.zig");
const goals = @import("goals.zig");
const coverage = @import("coverage.zig");
const alloc_profile = @import("perf/alloc_profile.zig");
const profile_command = @import("perf/profile_command.zig");
const bench_command = @import("perf/bench_command.zig");
const perf = @import("perf/search.zig");
const perf_budget = @import("perf/budget.zig");
const agent = @import("perf/agent.zig");
const suite = @import("suite_command.zig");
const suite_wire = @import("suite_wire.zig");
const trace_validate = @import("trace_validate.zig");
const crash_probe = @import("crash_probe.zig");
const crash_stack = @import("crash_stack.zig");
var return_box: bookkeeping.ReturnBox = .{};

/// The selected target's goal inventory and the goals the current input has
/// reached. See `registerGoalCoverage` for how libFuzzer reads the counters.
var goal_tracker: goals.Tracker = .{};
var goals_loaded = false;
/// libFuzzer pairs every counter with a PC table entry of two words.
var goal_pcs: [goals.max_goals][2]usize = undefined;
extern "c" fn __sanitizer_cov_8bit_counters_init(start: [*]u8, stop: [*]u8) void;
extern "c" fn __sanitizer_cov_pcs_init(begin: [*]const usize, end: [*]const usize) void;

var local_engine: observation.Engine = .{};
var child_local_engine: observation.Engine = .{};
var engine: *observation.Engine = &local_engine;

comptime {
    // Replace the RSS-ratcheting malloc from zig's bundled libc; see c_malloc.zig.
    if (!native.windows) _ = @import("c_malloc.zig");
    if (!std.mem.eql(u8, observation.metric_version, quality.metric_version)) {
        @compileError("observation and supervisor metric versions must agree");
    }
    // The supervisor validates the inventory the host declares, and a goal is
    // reached by an event, so the three limits must agree.
    if (goals.max_goals != quality.max_goals or goals.max_name_bytes != quality.max_goal_name_bytes or goals.max_name_bytes != observation.max_name_bytes) {
        @compileError("goal limits must agree with the supervisor and the event name limit");
    }
}

const max_input_len = quality.max_input_len;
const max_args = 256;

var roc_host: abi.RocHost = undefined;
var host_initialized = false;
/// The application's target, built once by `roc_star_build` in `initHost`.
/// The host owns one reference for the life of the process and lends Roc one
/// more for each call; see `heldTarget`. Everything allocated while it is
/// built is bookkeeping, so no input and no observation sees it.
var held_target: ?*abi.Target = null;
/// Retains the top-level target box across `--mutant=SLOT` substitution so its
/// closures remain valid and allocation counters stay untouched.
var root_held_target: ?*abi.Target = null;
var building_target = false;
var selected_target: u64 = 0;
var selected_name: [1025]u8 = undefined;
var target_argument: [1040]u8 = undefined;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
var translated_argv: [max_args][*:0]u8 = undefined;
var runs_arg: [128]u8 = undefined;
var time_arg: [128]u8 = undefined;
var max_input_size_arg: [128]u8 = undefined;
var timeout_arg: [128]u8 = undefined;
var dictionary_arg: [2048]u8 = undefined;
var seed_arg: [128]u8 = undefined;
var artifact_prefix_arg: [4096]u8 = undefined;
var sanitizer_crash_state: u8 = 0;
var sanitizer_death_callback: ?*const fn () callconv(.c) void = null;
var executable_name: []const u8 = "TARGET";
var current_input_ptr: ?[*]const u8 = null;
var current_input_len: usize = 0;
var friendly_run_active = false;
var leak_detection_enabled = true;
var artifact_directory: []const u8 = ".roc-star";
/// Standalone workers report a nonzero exit; libFuzzer workers save artifacts.
var standalone_worker = false;

/// The Roc ABI requires an allocation to succeed or not return. A request the
/// allocator cannot serve ends the run the way a crash does, so the input that
/// asked for it is saved.
fn outOfMemory() noreturn {
    // A program can crash with the next line's words, and not with this line.
    writeErr("[roc-star out of memory] the system refused an allocation\n");
    writeErr("[roc crashed] out of memory\n");
    finishRocFailure();
}

fn impossibleAllocation(length: usize) noreturn {
    var buffer: [160]u8 = undefined;
    const said = std.fmt.bufPrint(&buffer, "the program asked for {d} bytes in one allocation, more than any process can address", .{length}) catch unreachable;
    if (standalone_evidence != null) last_failure = std.heap.c_allocator.dupe(u8, said) catch null;
    writeErr("[roc crashed] ");
    writeErr(said);
    writeErr("\n");
    finishRocFailure();
}

fn hostAlloc(_: *abi.RocHost, length: usize, alignment: usize) callconv(.c) *anyopaque {
    return roc_alloc(length, alignment);
}

fn hostDealloc(_: *abi.RocHost, ptr: *anyopaque, alignment: usize) callconv(.c) void {
    roc_dealloc(ptr, alignment);
}

fn hostRealloc(_: *abi.RocHost, ptr: *anyopaque, length: usize, alignment: usize) callconv(.c) *anyopaque {
    return roc_realloc(ptr, length, alignment);
}

fn hostDbg(_: *abi.RocHost, bytes: [*]const u8, len: usize) callconv(.c) void {
    roc_dbg(bytes, len);
}

fn hostExpectFailed(_: *abi.RocHost, bytes: [*]const u8, len: usize) callconv(.c) void {
    roc_expect_failed(bytes, len);
}

fn hostCrashed(_: *abi.RocHost, bytes: [*]const u8, len: usize) callconv(.c) void {
    roc_crashed(bytes, len);
}

fn initHost() void {
    if (host_initialized) return;
    roc_host = .{
        .env = @ptrFromInt(1),
        .roc_alloc = &hostAlloc,
        .roc_dealloc = &hostDealloc,
        .roc_realloc = &hostRealloc,
        .roc_dbg = &hostDbg,
        .roc_expect_failed = &hostExpectFailed,
        .roc_crashed = &hostCrashed,
    };
    host_initialized = true;
    // An event's time is read from this clock when the app makes the event.
    observation.clock = &profile_command.nowNs;
    // Before any input or measured region, so the live balance each input
    // samples already includes the target. A crash here ends the process
    // before the first command runs.
    building_target = true;
    held_target = abi.roc_star_build();
    building_target = false;
}

/// The held target for one call into Roc. A provided function consumes the
/// box it is passed, so each call gets a reference of its own and the host's
/// stays: the box is never unique in Roc, is never freed, and nothing it holds
/// is mutated in place.
fn heldTarget() *abi.Target {
    const built = held_target.?;
    abi.increfBox(built, 1);
    return built;
}

fn allocImpl(length: usize, alignment: usize, internal: bool) ?*anyopaque {
    if (!bookkeeping.addressable(length)) impossibleAllocation(length);
    const metadata = bookkeeping.pack(length, internal) catch |err| invalidMetric(err);
    const actual_alignment = @max(alignment, @alignOf(usize));
    const header_len = actual_alignment;
    const total = std.math.add(usize, length, header_len) catch return null;
    var base: ?*anyopaque = large_blocks.take(total, actual_alignment);
    if (base == null) {
        if (native.windows) {
            base = native._aligned_malloc(total, actual_alignment) orelse return null;
        } else if (std.c.posix_memalign(&base, actual_alignment, total) != 0) return null;
    }
    const base_bytes: [*]u8 = @ptrCast(base.?);
    const size_ptr: *usize = @ptrFromInt(@intFromPtr(base_bytes) + header_len - @sizeOf(usize));
    size_ptr.* = metadata;
    return @ptrFromInt(@intFromPtr(base_bytes) + header_len);
}

/// Allocation counters served to the running Roc target. `Star.alloc_count!`
/// and `Star.live_alloc_count!` read these, so a target can assert how many
/// allocations a region performed and whether that region left anything
/// outstanding.
///
/// Private measurement ownership containers and the held target are excluded
/// from these counters.
/// `g_fresh_alloc_count` counts application `roc_alloc` calls alone (excluding
/// `roc_realloc`, matching `Stats.allocs`). `g_alloc_count` counts application
/// `roc_alloc` and `roc_realloc` calls, matching the roc test platform's
/// `Host.alloc_count!`. `g_live_alloc_count` is the number of allocations
/// still outstanding: a realloc replaces one block with another and so leaves
/// the balance unchanged, which is why the reallocation path frees through
/// the uncounted `deallocImpl` rather than `roc_dealloc`.
///
/// `g_realloc_count` and `g_dealloc_count` count `roc_realloc` and
/// `roc_dealloc` calls alone, so `g_fresh_alloc_count + g_realloc_count ==
/// g_alloc_count`. `g_requested_bytes` adds each allocation's length and each
/// reallocation's full new length, failing on overflow. Only served requests
/// are counted: one that fails ends the run.
var g_fresh_alloc_count: u64 = 0;
var g_alloc_count: u64 = 0;
var g_live_alloc_count: u64 = 0;
var g_realloc_count: u64 = 0;
var g_dealloc_count: u64 = 0;
var g_requested_bytes: u64 = 0;
// Include private ownership containers and the held target in the
// invocation-wide leak check; each input samples it before and after.
var physical_live_allocs: u64 = 0;
var physical_live_bytes: u64 = 0;

fn checkedAdd(value: *u64, amount: u64) void {
    value.* = std.math.add(u64, value.*, amount) catch {
        engine.metric_valid = false;
        observationFailure(error.Overflow);
    };
}

fn invalidMetric(err: anyerror) noreturn {
    engine.metric_valid = false;
    observationFailure(err);
}

fn observationFailure(err: anyerror) noreturn {
    writeErr("[roc-star invalid observation] ");
    writeErr(@errorName(err));
    writeErr("\n");
    finishRocFailure();
}

fn allocationMetadata(ptr: *anyopaque) usize {
    const size: *const usize = @ptrFromInt(@intFromPtr(ptr) - @sizeOf(usize));
    return size.*;
}

fn deallocImpl(ptr: *anyopaque, alignment: usize) void {
    const header_len = @max(alignment, @alignOf(usize));
    const base: *anyopaque = @ptrFromInt(@intFromPtr(ptr) - header_len);
    const total = bookkeeping.length(allocationMetadata(ptr)) + header_len;
    if (large_blocks.keep(base, total, @max(alignment, @alignOf(usize)))) return;
    if (native.windows) native._aligned_free(base) else std.c.free(base);
}

/// During `bench`, freed large blocks are kept for the next run of the case
/// instead of going back to the system. macOS maps a large allocation fresh
/// on every request and the kernel zeroes its pages on first touch, work
/// that the instruction counter includes: a 1 MiB `List.repeat` measured
/// 710 k instructions per run with it, a few thousand without. Bench runs
/// repeat the same allocations, so a block of the same size class serves
/// the next run with its pages already resident. Other commands do not use
/// it.
const large_blocks = struct {
    const min_bytes = 64 * 1024;
    const slots = 16;
    const max_kept_bytes = 512 * 1024 * 1024;
    var bases: [slots]?*anyopaque = @splat(null);
    var sizes: [slots]usize = @splat(0);
    var aligns: [slots]usize = @splat(0);
    var kept_bytes: usize = 0;

    fn take(total: usize, alignment: usize) ?*anyopaque {
        if (!bench_command.armed or total < min_bytes) return null;
        for (&bases, &sizes, &aligns) |*b, *sz, al| {
            const block = b.* orelse continue;
            // Same alignment, and no more than a quarter larger.
            if (al != alignment or sz.* < total or sz.* > total + total / 4) continue;
            b.* = null;
            kept_bytes -= sz.*;
            // The header records the requested length; the block keeps its
            // size for when it is kept again.
            return block;
        }
        return null;
    }

    fn keep(base: *anyopaque, total: usize, alignment: usize) bool {
        if (!bench_command.armed or total < min_bytes or kept_bytes + total > max_kept_bytes) return false;
        for (&bases, &sizes, &aligns) |*b, *sz, *al| {
            if (b.* != null) continue;
            b.* = base;
            sz.* = total;
            al.* = alignment;
            kept_bytes += total;
            return true;
        }
        return false;
    }
};

pub export fn roc_alloc(length: usize, alignment: usize) callconv(.c) *anyopaque {
    const ptr = allocImpl(length, alignment, false) orelse outOfMemory();
    const internal = building_target or (return_box.claim(@intFromPtr(ptr), length) catch |err| invalidMetric(err));
    if (internal) {
        const metadata: *usize = @ptrFromInt(@intFromPtr(ptr) - @sizeOf(usize));
        metadata.* = bookkeeping.pack(length, true) catch |err| invalidMetric(err);
    }
    checkedAdd(&physical_live_allocs, 1);
    checkedAdd(&physical_live_bytes, length);
    memory_limit.grew(physical_live_bytes);
    if (!internal) {
        checkedAdd(&g_fresh_alloc_count, 1);
        checkedAdd(&g_alloc_count, 1);
        checkedAdd(&g_live_alloc_count, 1);
        checkedAdd(&g_requested_bytes, length);
        engine.alloc(length) catch |err| observationFailure(err);
        if (alloc_profile.active) alloc_profile.onAlloc(ptr, length);
        if (perf.tracking) perf.onAlloc(length);
        if (bench_command.measuring) bench_command.onAlloc(length);
    }
    return ptr;
}

pub export fn roc_dealloc(ptr: *anyopaque, alignment: usize) callconv(.c) void {
    const metadata = allocationMetadata(ptr);
    const old_length = bookkeeping.length(metadata);
    if (physical_live_allocs == 0 or physical_live_bytes < old_length) invalidMetric(error.InvalidAllocation);
    physical_live_allocs -= 1;
    physical_live_bytes -= old_length;
    if (!bookkeeping.isBookkeeping(metadata)) {
        engine.dealloc(old_length) catch |err| observationFailure(err);
        if (g_live_alloc_count == 0) invalidMetric(error.InvalidAllocation);
        g_live_alloc_count -= 1;
        checkedAdd(&g_dealloc_count, 1);
        if (alloc_profile.active) alloc_profile.onFree(ptr);
        if (perf.tracking) perf.onDealloc(old_length);
        if (bench_command.measuring) bench_command.onDealloc(old_length);
    }
    deallocImpl(ptr, alignment);
}

pub export fn roc_realloc(ptr: *anyopaque, new_length: usize, alignment: usize) callconv(.c) *anyopaque {
    const metadata = allocationMetadata(ptr);
    const old_length = bookkeeping.length(metadata);
    const internal = bookkeeping.isBookkeeping(metadata);
    const new_ptr = allocImpl(new_length, alignment, internal) orelse outOfMemory();
    if (physical_live_allocs == 0 or physical_live_bytes < old_length) invalidMetric(error.InvalidAllocation);
    physical_live_bytes -= old_length;
    checkedAdd(&physical_live_bytes, new_length);
    memory_limit.grew(physical_live_bytes);
    if (!internal) {
        checkedAdd(&g_alloc_count, 1);
        checkedAdd(&g_realloc_count, 1);
        checkedAdd(&g_requested_bytes, new_length);
        engine.realloc(old_length, new_length) catch |err| observationFailure(err);
        if (perf.tracking) perf.onRealloc(old_length, new_length);
        if (bench_command.measuring) bench_command.onRealloc(old_length, new_length);
    }
    if (!internal and alloc_profile.active) alloc_profile.onRealloc(ptr, new_ptr, old_length, new_length);
    const copy_len = @min(old_length, new_length);
    @memcpy(@as([*]u8, @ptrCast(new_ptr))[0..copy_len], @as([*]const u8, @ptrCast(ptr))[0..copy_len]);
    deallocImpl(ptr, alignment);
    return new_ptr;
}

/// Star.alloc_count! (hosted): () => U64 involves no refcounted values, so
/// under the hosted C ABI it takes no parameters.
fn hostedAllocCount() callconv(.c) u64 {
    return g_alloc_count;
}

/// Star.live_alloc_count! (hosted): () => U64.
fn hostedLiveAllocCount() callconv(.c) u64 {
    return g_live_alloc_count;
}

/// Star.realloc_count! (hosted): () => U64.
fn hostedReallocCount() callconv(.c) u64 {
    return g_realloc_count;
}

/// Star.dealloc_count! (hosted): () => U64.
fn hostedDeallocCount() callconv(.c) u64 {
    return g_dealloc_count;
}

/// Star.requested_bytes! (hosted): () => U64.
fn hostedRequestedBytes() callconv(.c) u64 {
    return g_requested_bytes;
}

/// Star.counters! (hosted): () => Counters.
fn hostedCounters() callconv(.c) abi.StarCounters {
    return .{
        .allocs = g_fresh_alloc_count,
        .deallocs = g_dealloc_count,
        .live_allocs = g_live_alloc_count,
        .reallocs = g_realloc_count,
        .requested_bytes = g_requested_bytes,
    };
}

const LoweringPolicy = abi.BoxyDevOrBoxySpeedOrLssDevOrLssSpeed;
var g_lowering_policy: LoweringPolicy = .lss_speed;

fn parseLoweringPolicy(raw: []const u8) ?LoweringPolicy {
    if (std.mem.eql(u8, raw, "lss-speed")) return .lss_speed;
    if (std.mem.eql(u8, raw, "lss-dev")) return .lss_dev;
    if (std.mem.eql(u8, raw, "boxy-speed")) return .boxy_speed;
    if (std.mem.eql(u8, raw, "boxy-dev")) return .boxy_dev;
    return null;
}

fn loweringPolicyName(policy: LoweringPolicy) [:0]const u8 {
    return switch (policy) {
        .lss_speed => "lss-speed",
        .lss_dev => "lss-dev",
        .boxy_speed => "boxy-speed",
        .boxy_dev => "boxy-dev",
    };
}

fn invalidPolicyError(source: []const u8, value: []const u8) noreturn {
    writeErr("invalid lowering policy ");
    writeErr(source);
    writeErr(": '");
    writeErr(value);
    writeErr("' (expected one of: lss-speed, lss-dev, boxy-speed, boxy-dev)\n");
    std.c._exit(2);
}

fn syncZigGlobalEnviron() void {
    if (native.windows) {
        std.Io.Threaded.global_single_threaded.environ = .{
            .process_environ = .{ .block = .global },
        };
    } else {
        const c_env = struct {
            extern "c" var environ: [*:null]?[*:0]u8;
        };
        var len: usize = 0;
        while (c_env.environ[len] != null) : (len += 1) {}
        std.Io.Threaded.global_single_threaded.environ = .{
            .process_environ = .{ .block = .{ .slice = c_env.environ[0..len :null] } },
        };
    }
    std.Io.Threaded.global_single_threaded.environ_initialized = false;
}

/// Remove `--policy=MODE` / `--policy MODE` from argv (except after `raw`,
/// which passes native flags through untouched), validate the mode, and
/// propagate it via `ROC_STAR_POLICY` to supervised child workers.
fn configurePolicy(argc: *c_int, argv: *[*][*:0]u8) void {
    var requested: ?LoweringPolicy = null;
    var input: usize = 1;
    var output: usize = 1;
    var saw_command = false;
    const original_count: usize = @intCast(argc.*);
    while (input < original_count) : (input += 1) {
        const argument = std.mem.span(argv.*[input]);
        if (!saw_command and !std.mem.startsWith(u8, argument, "-")) {
            saw_command = true;
            if (std.mem.eql(u8, argument, "raw")) {
                while (input < original_count) : (input += 1) {
                    argv.*[output] = argv.*[input];
                    output += 1;
                }
                break;
            }
        }
        if (std.mem.eql(u8, argument, "--target") or std.mem.eql(u8, argument, "--mutant")) {
            argv.*[output] = argv.*[input];
            output += 1;
            if (input + 1 < original_count) {
                input += 1;
                argv.*[output] = argv.*[input];
                output += 1;
            }
            continue;
        }
        if (std.mem.eql(u8, argument, "--policy") or std.mem.startsWith(u8, argument, "--policy=")) {
            if (requested != null) {
                writeErr("specify at most one --policy\n");
                std.c._exit(2);
            }
            const raw = if (std.mem.eql(u8, argument, "--policy")) blk: {
                input += 1;
                if (input >= original_count) {
                    writeErr("--policy requires a mode (expected one of: lss-speed, lss-dev, boxy-speed, boxy-dev)\n");
                    std.c._exit(2);
                }
                break :blk std.mem.span(argv.*[input]);
            } else argument[9..];
            if (raw.len == 0) {
                writeErr("--policy requires a mode (expected one of: lss-speed, lss-dev, boxy-speed, boxy-dev)\n");
                std.c._exit(2);
            }
            requested = parseLoweringPolicy(raw) orelse invalidPolicyError("in --policy", raw);
        } else {
            argv.*[output] = argv.*[input];
            output += 1;
        }
    }
    argc.* = @intCast(output);
    if (requested) |policy| {
        g_lowering_policy = policy;
        if (setenv("ROC_STAR_POLICY", loweringPolicyName(policy).ptr, 1) != 0) {
            writeErr("cannot pass lowering policy to workers\n");
            std.c._exit(2);
        }
        syncZigGlobalEnviron();
        return;
    }
    if (getenv("ROC_STAR_POLICY")) |inherited| {
        const raw = std.mem.span(inherited);
        if (raw.len == 0) {
            g_lowering_policy = .lss_speed;
        } else {
            g_lowering_policy = parseLoweringPolicy(raw) orelse invalidPolicyError("in ROC_STAR_POLICY", raw);
        }
    } else {
        g_lowering_policy = .lss_speed;
    }
    syncZigGlobalEnviron();
}

/// Star.lowering_policy! (hosted): () => LoweringMode.
fn hostedLoweringPolicy() callconv(.c) LoweringPolicy {
    return g_lowering_policy;
}

fn detachForCrashProbeChild() void {
    child_local_engine = engine.*;
    engine = &child_local_engine;
    quality.detachForProbeChild();
    suite_wire.detachForProbeChild();
}

fn crashProbeTargetArg() []const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrCast(&target_argument)));
}

fn crashProbeCurrentInput() []const u8 {
    return if (current_input_len == 0) &.{} else current_input_ptr.?[0..current_input_len];
}

fn crashProbeGoalMatched(tag: []const u8) void {
    var goal_buf: [goals.max_name_bytes]u8 = undefined;
    const goal_name = std.fmt.bufPrint(&goal_buf, "crash:{s}", .{tag}) catch return;
    // Direct event call avoids polluting healthUnmatchedMark for undeclared crash tags.
    goal_tracker.event(goal_name);
}

fn crashProbeFailInput(msg: []const u8) noreturn {
    writeErr("[roc-star crash probe] ");
    writeErr(msg);
    writeErr("\n");
    finishRocFailure();
}

/// The probe could not run, which says nothing about the program under test.
fn crashProbeHostError(msg: []const u8) noreturn {
    writeErr("roc-star: ");
    writeErr(msg);
    writeErr("\n");
    std.c._exit(2);
}

fn crashProbeHeld() noreturn {
    endAfterLimit();
    unreachable;
}

/// Star.crash_probe_enter! (hosted): Str, Str => U8.
fn hostedCrashProbeEnter(tag: abi.RocStr, expected: abi.RocStr) callconv(.c) u8 {
    var tag_buf: [crash_probe.max_tag_bytes]u8 = undefined;
    var expected_buf: [crash_probe.max_expected_bytes]u8 = undefined;
    const tag_slice = tag.asSlice();
    const expected_slice = expected.asSlice();
    if (tag_slice.len == 0 or tag_slice.len > tag_buf.len) {
        tag.decref(&roc_host);
        expected.decref(&roc_host);
        crashProbeFailInput("crash probe tag must be 1..122 UTF-8 bytes");
    }
    if (expected_slice.len > expected_buf.len) {
        tag.decref(&roc_host);
        expected.decref(&roc_host);
        crashProbeFailInput("crash probe expected substring exceeds 4096 bytes");
    }
    const tag_len = tag_slice.len;
    const expected_len = expected_slice.len;
    @memcpy(tag_buf[0..tag_len], tag_slice);
    @memcpy(expected_buf[0..expected_len], expected_slice);
    tag.decref(&roc_host);
    expected.decref(&roc_host);
    return crash_probe.enter(
        tag_buf[0..tag_len],
        expected_buf[0..expected_len],
        standalone_worker,
        bench_command.measuring,
        engine,
        .{
            .detach_for_child = &detachForCrashProbeChild,
            .target_arg = &crashProbeTargetArg,
            .current_input = &crashProbeCurrentInput,
            .on_goal_matched = &crashProbeGoalMatched,
            .on_fail_input = &crashProbeFailInput,
            .on_host_error = &crashProbeHostError,
            .on_held = &crashProbeHeld,
        },
    );
}

/// Star.crash_probe_did_not_crash! (hosted): Str, Str => {}.
fn hostedCrashProbeDidNotCrash(tag: abi.RocStr, expected: abi.RocStr) callconv(.c) void {
    tag.decref(&roc_host);
    expected.decref(&roc_host);
    if (crash_probe.inChild()) crash_probe.childDidNotCrash();
    crashProbeFailInput("crash_probe_did_not_crash! called outside a probe child");
}

fn hostedScopeStart(label: abi.RocStr) callconv(.c) u64 {
    var copy: [observation.max_name_bytes]u8 = undefined;
    const bytes = label.asSlice();
    if (bytes.len > copy.len) invalidMetric(error.NameTooLong);
    const len = bytes.len;
    @memcpy(copy[0..len], bytes);
    label.decref(&roc_host);
    return engine.start(copy[0..len]) catch |err| observationFailure(err);
}

fn hostedScopeFinish(id: u64) callconv(.c) abi.StarScope_finish {
    if (return_box.scope != null) invalidMetric(error.UnfinishedReturnBox);
    const stats = engine.finish(id) catch |err| observationFailure(err);
    // A completed child region is an event in its parent, as a mark is.
    if (goal_tracker.count != 0 and engine.depth != 0) {
        const region_name = engine.regionName(id);
        if (goal_tracker.find(region_name) == null) quality.healthUnmatchedMark(region_name);
        goal_tracker.event(region_name);
    }
    var result: abi.StarScope_finish = undefined;
    inline for (@typeInfo(observation.Stats).@"struct".field_names) |name| {
        @field(result, name) = @field(stats, name);
    }
    return result;
}

fn hostedPrepareReturnBox() callconv(.c) void {
    if (engine.depth == 0) invalidMetric(error.NoActiveScope);
    const id = engine.regions[engine.stack[engine.depth - 1]].id;
    return_box.prepare(id) catch |err| invalidMetric(err);
}

fn hostedScopeFinishReturn(id: u64, value: abi.RocBox) callconv(.c) abi.StarScope_finish_return {
    return_box.finish(id, @intFromPtr(value)) catch |err| invalidMetric(err);
    // Transfer the opaque owned box back to Roc unchanged. Its payload remains
    // alive through finish even when the caller projects only the statistics.
    return .{ .value = value, .stats = hostedScopeFinish(id) };
}

fn hostedMark(label: abi.RocStr) callconv(.c) void {
    defer label.decref(&roc_host);
    const slice = label.asSlice();
    engine.mark(slice) catch |err| observationFailure(err);
    directEvent(slice);
}

/// Star.event_encoded! (hosted): Str, List(U8) => {}. A direct event with
/// its value in the platform's encoding.
fn hostedEvent(label: abi.RocStr, value: abi.RocListWith(u8, false)) callconv(.c) void {
    defer label.decref(&roc_host);
    defer value.decref(&roc_host);
    const slice = label.asSlice();
    engine.emit(slice, value.items()) catch |err| observationFailure(err);
    directEvent(slice);
}

/// What a direct event is to the goals, with or without a value.
fn directEvent(name: []const u8) void {
    if (goal_tracker.count != 0 and goal_tracker.find(name) == null) quality.healthUnmatchedMark(name);
    goal_tracker.event(name);
}

fn hostedBefore(first: abi.RocStr, second: abi.RocStr) callconv(.c) void {
    defer first.decref(&roc_host);
    defer second.decref(&roc_host);
    engine.before(first.asSlice(), second.asSlice()) catch |err| observationFailure(err);
}

fn hostedCount(label: abi.RocStr, expected: u64) callconv(.c) void {
    defer label.decref(&roc_host);
    engine.count(label.asSlice(), expected) catch |err| observationFailure(err);
}

fn hostedForbidden(label: abi.RocStr) callconv(.c) void {
    defer label.decref(&roc_host);
    engine.forbidden(label.asSlice()) catch |err| observationFailure(err);
}

// The measured region of a Bench run (platform/Bench.roc). Each hook does as
// little as it can: `start` reads the clocks last and `stop` reads them first,
// so what lies between them is the run and the call into it.

/// Bench.input! (hosted): Box(a) => Box(a). The runner hands the input back
/// unchanged; the compiler cannot see that it does, so it cannot fold a
/// `setup` it could evaluate at build time into `run`.
fn hostedBenchInput(value: abi.RocBox) callconv(.c) abi.RocBox {
    return value;
}

/// Bench.start! (hosted): () => {}.
fn hostedBenchStart() callconv(.c) void {
    bench_command.regionStart();
}

/// Bench.stop! (hosted): () => {}.
fn hostedBenchStop() callconv(.c) void {
    bench_command.regionStop();
}

/// Bench.done! (hosted): Box(a) => Box(a). Receives the run's input and result
/// after the clocks stopped and hands them back for Roc to release, so their
/// release is outside the measurement and the result is used.
fn hostedBenchDone(value: abi.RocBox) callconv(.c) abi.RocBox {
    bench_command.regionDone();
    return value;
}

/// Bench.wants_size! (hosted): () => Bool.
fn hostedBenchWantsSize() callconv(.c) bool {
    return bench_command.wants_size;
}

/// Bench.size! (hosted): List(U8) => {}. The encoded sizes `measure` read.
fn hostedBenchSize(encoded: abi.RocListWith(u8, false)) callconv(.c) void {
    defer encoded.decref(&roc_host);
    bench_command.reportSize(encoded.items());
}

/// The check that the platform says is about to crash (Telemetry.failed_check!).
/// A program cannot call that, so it cannot name a check here.
var failed_check: [512]u8 = undefined;
var failed_check_len: usize = 0;

fn hostedTelemetry(tag_number: u32, encoded: abi.RocListWith(u8, false)) callconv(.c) void {
    defer encoded.decref(&roc_host);
    if (tag_number == 23) {
        quality.breadcrumbAppend(encoded.items());
        return;
    }
    if (tag_number == 28) {
        quality.breadcrumb(encoded.items());
        return;
    }
    if (tag_number == 64) {
        failed_check_len = @min(failed_check.len, encoded.items().len);
        @memcpy(failed_check[0..failed_check_len], encoded.items()[0..failed_check_len]);
        std.mem.replaceScalar(u8, failed_check[0..failed_check_len], '\n', ' ');
        return;
    }
    if (tag_number == 30) {
        quality.traceFacts(encoded.items());
        return;
    }
    const compact_tag = tag_number & 0xff;
    if (compact_tag >= 24 and compact_tag <= 27) {
        quality.healthModel(@intCast(compact_tag), tag_number >> 8);
        return;
    }
    if (tag_number == 65) {
        // Empty when the compiled function returned.
        replaying = if (encoded.items().len == 0) null else std.heap.c_allocator.dupe(u8, encoded.items()) catch outOfMemory();
        return;
    }
    if (compact_tag == 31) {
        quality.healthWalkChoices(tag_number >> 8);
        return;
    }
    if ((tag_number >= 1 and tag_number <= 11) or tag_number == 29) {
        suite_wire.emitRaw(@fromBackingInt(@intCast(tag_number)), encoded.items());
        return;
    }
    selectionError("invalid Roc suite telemetry tag");
}

fn hostedDiagnosticMode() callconv(.c) bool {
    const val = std.c.getenv("ROC_STAR_WALK_DIAGNOSTIC") orelse return false;
    return std.mem.eql(u8, std.mem.span(val), "1");
}

comptime {
    @export(&hostedTelemetry, .{ .name = "roc_star_telemetry_emit", .visibility = .hidden });
    @export(&hostedDiagnosticMode, .{ .name = "roc_star_diagnostic_mode", .visibility = .hidden });
    @export(&hostedBenchInput, .{ .name = "roc_star_bench_input", .visibility = .hidden });
    @export(&hostedBenchStart, .{ .name = "roc_star_bench_start", .visibility = .hidden });
    @export(&hostedBenchStop, .{ .name = "roc_star_bench_stop", .visibility = .hidden });
    @export(&hostedBenchDone, .{ .name = "roc_star_bench_done", .visibility = .hidden });
    @export(&hostedBenchWantsSize, .{ .name = "roc_star_bench_wants_size", .visibility = .hidden });
    @export(&hostedBenchSize, .{ .name = "roc_star_bench_size", .visibility = .hidden });
}

comptime {
    @export(&hostedScopeStart, .{ .name = "roc_star_scope_start", .visibility = .hidden });
    @export(&hostedScopeFinish, .{ .name = "roc_star_scope_finish", .visibility = .hidden });
    @export(&hostedPrepareReturnBox, .{ .name = "roc_star_prepare_return_box", .visibility = .hidden });
    @export(&hostedScopeFinishReturn, .{ .name = "roc_star_scope_finish_return", .visibility = .hidden });
    @export(&hostedMark, .{ .name = "roc_star_mark", .visibility = .hidden });
    @export(&hostedEvent, .{ .name = "roc_star_event", .visibility = .hidden });
    @export(&hostedBefore, .{ .name = "roc_star_before", .visibility = .hidden });
    @export(&hostedCount, .{ .name = "roc_star_count", .visibility = .hidden });
    @export(&hostedForbidden, .{ .name = "roc_star_forbidden", .visibility = .hidden });
}

comptime {
    @export(&hostedAllocCount, .{ .name = "roc_star_alloc_count", .visibility = .hidden });
    @export(&hostedLiveAllocCount, .{ .name = "roc_star_live_alloc_count", .visibility = .hidden });
    @export(&hostedReallocCount, .{ .name = "roc_star_realloc_count", .visibility = .hidden });
    @export(&hostedDeallocCount, .{ .name = "roc_star_dealloc_count", .visibility = .hidden });
    @export(&hostedRequestedBytes, .{ .name = "roc_star_requested_bytes", .visibility = .hidden });
    @export(&hostedCounters, .{ .name = "roc_star_counters", .visibility = .hidden });
    @export(&hostedLoweringPolicy, .{ .name = "roc_star_lowering_policy", .visibility = .hidden });
    @export(&hostedCrashProbeEnter, .{ .name = "roc_star_crash_probe_enter", .visibility = .hidden });
    @export(&hostedCrashProbeDidNotCrash, .{ .name = "roc_star_crash_probe_did_not_crash", .visibility = .hidden });
}

/// Text of the program under test, after a mark of the host's on the same
/// line. Its later lines are indented, so that none of them can be read as a
/// line of the host's or of libFuzzer's (see `host_signs` in the supervisor).
fn writeProgramText(text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    writeErr(lines.first());
    while (lines.next()) |line| {
        writeErr("\n  ");
        writeErr(line);
    }
}

pub export fn roc_dbg(bytes: [*]const u8, len: usize) callconv(.c) void {
    writeErr("[roc dbg] ");
    writeProgramText(bytes[0..len]);
    writeErr("\n");
}

pub export fn roc_expect_failed(bytes: [*]const u8, len: usize) callconv(.c) void {
    if (crash_probe.inChild()) crash_probe.childExpectFailed(bytes[0..len]);
    if (crash_probe.inReexecBeforeTarget()) std.c._exit(crash_probe.exit_nondeterminism);
    endReplay(bytes[0..len]);
    writeErr("[roc expect failed] ");
    writeProgramText(bytes[0..len]);
    writeErr("\n");
    finishRocFailure();
}

pub export fn roc_crashed(bytes: [*]const u8, len: usize) callconv(.c) void {
    if (crash_probe.inChild()) crash_probe.childCrashed(bytes[0..len]);
    if (crash_probe.inReexecBeforeTarget()) std.c._exit(crash_probe.exit_nondeterminism);
    endReplay(bytes[0..len]);
    if (standalone_evidence != null) last_failure = std.heap.c_allocator.dupe(u8, bytes[0..len]) catch null;
    if (failed_check_len != 0) {
        writeErr(quality.failed_check_mark);
        writeErr(failed_check[0..failed_check_len]);
        writeErr("\n");
    }
    writeErr("[roc crashed] ");
    writeProgramText(bytes[0..len]);
    writeErr("\n");
    finishRocFailure();
}

fn writeFd(fd: c_int, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const written = native.write(fd, rest.ptr, rest.len);
        if (written <= 0) return;
        rest = rest[@intCast(written)..];
    }
}

fn writeOut(bytes: []const u8) void {
    writeFd(1, bytes);
}

fn writeErr(bytes: []const u8) void {
    writeFd(2, bytes);
}

/// What the target said when it crashed, for the verdict of a run outside a suite.
var last_failure: ?[]const u8 = null;

fn finishRocFailure() noreturn {
    if (crash_probe.inChild()) crash_probe.childUnexpectedFailure();
    if (crash_probe.inReexecBeforeTarget()) std.c._exit(crash_probe.exit_nondeterminism);
    // No command has begun: the program is wrong, and no input is to blame.
    if (held_target == null) {
        writeErr("roc-star: the program crashed while it made its target, so nothing was checked\n");
        std.c._exit(2);
    }
    perf.flushWitnesses();
    if (bench_command.current_case) |name| {
        // A bench case runs in a process of its own; the bench marks the
        // case failed and goes on.
        writeErr("[roc-star bench] the case that failed: ");
        writeErr(name);
        writeErr(if (bench_command.measuring) " (in run)\n" else " (in setup)\n");
        std.c._exit(1);
    }
    if (profile_command.current_name) |name| {
        writeErr("[roc-star profile] the input that failed: ");
        writeErr(name);
        writeErr("\n");
    }
    // A single-input worker runs outside libFuzzer. The supervisor owns its
    // original bytes and observation storage, including on a fatal exit.
    if (standalone_worker) {
        printStandaloneVerdict(.@"error", last_failure);
        std.c._exit(1);
    }
    if (friendly_run_active) {
        if (sanitizer_death_callback) |callback| {
            // libFuzzer owns artifact formatting and persistence. Its death
            // callback writes the current unit.
            callback();
            std.c._exit(77);
        }
    }
    std.c.abort();
}

/// End a process whose input used up its time or was given up. The thread that
/// watches calls this while the input still runs.
fn endAfterLimit() void {
    if (!standalone_worker) if (sanitizer_death_callback) |callback| {
        // libFuzzer writes the input down.
        callback();
        std.c._exit(77);
    };
    std.c._exit(1);
}

fn makeInput(bytes: []const u8) abi.RocListWith(u8, false) {
    return abi.RocListWith(u8, false).fromSlice(bytes, &roc_host);
}

fn printName() void {
    const name = abi.roc_star_name(heldTarget(), selected_target);
    writeOut(name.asSlice());
    name.decref(&roc_host);
}

fn prepareExamples(allocator: std.mem.Allocator) ![]const quality.Example {
    const count = abi.roc_star_example_count(heldTarget(), selected_target);
    if (count > 4096) return error.TooManyExamples;
    const examples = try allocator.alloc(quality.Example, @intCast(count));
    for (examples, 0..) |*example, index| {
        const prepared = abi.roc_star_example(heldTarget(), selected_target, @intCast(index));
        defer prepared.decref(&roc_host);
        if (prepared.bytes.items().len > max_input_len) return error.ExampleTooLarge;
        example.* = .{
            .name = try allocator.dupe(u8, prepared.name.asSlice()),
            .revision = try allocator.dupe(u8, prepared.revision.asSlice()),
            .bytes = try allocator.dupe(u8, prepared.bytes.items()),
            .shown_sha256 = try allocator.dupe(u8, prepared.shown_sha256.asSlice()),
        };
    }
    return examples;
}

/// Copy the selected target's goal inventory out of Roc once per process.
fn loadGoals() void {
    if (goals_loaded) return;
    goals_loaded = true;
    const names = abi.roc_star_goals(heldTarget(), selected_target);
    defer names.deinit(&roc_host);
    for (names.items()) |name| {
        _ = goal_tracker.declare(name.asSlice()) catch |err| goalInventoryError(err, name.asSlice());
    }
    loadBudgets();
    perf.refresh();
}

/// The budgets `Target.with_budget` declared for the selected target.
fn loadBudgets() void {
    const declared = abi.roc_star_budgets(heldTarget(), selected_target);
    defer declared.decref(&roc_host);
    for (declared.items()) |b| {
        const one = declaredBudget(b);
        perf_budget.addDeclared(one.metric, one.per_byte, one.limit) catch |err| {
            writeErr("roc-star: invalid budgets declared by Target.with_budget: ");
            writeErr(@errorName(err));
            writeErr("\n");
            std.c._exit(2);
        };
    }
}

fn declaredBudget(b: anytype) perf_budget.Budget {
    const Tag = @TypeOf(b.tag);
    const metric: perf_budget.Metric, const per_byte: bool = switch (b.tag) {
        Tag.MaxInstructions => .{ .instructions, false },
        Tag.MaxInstructionsPerByte => .{ .instructions, true },
        Tag.MaxAllocs => .{ .allocs, false },
        Tag.MaxAllocsPerByte => .{ .allocs, true },
        Tag.MaxAllocBytes => .{ .alloc_bytes, false },
        Tag.MaxAllocBytesPerByte => .{ .alloc_bytes, true },
        Tag.MaxPeakLiveBytes => .{ .peak_live_bytes, false },
        Tag.MaxReallocMovedBytes => .{ .realloc_moved_bytes, false },
        Tag.MaxStackBytes => .{ .stack_bytes, false },
    };
    // Every payload is the U64 limit.
    return .{ .metric = metric, .per_byte = per_byte, .limit = b.payload_max_instructions(), .source = .declared };
}

/// The same budgets for the recording of a suite, as command-line options.
fn suiteBudgets(allocator: std.mem.Allocator, index: u64) []const []const u8 {
    const declared = abi.roc_star_budgets(heldTarget(), index);
    defer declared.decref(&roc_host);
    const flags = allocator.alloc([]const u8, declared.items().len) catch outOfMemory();
    for (flags, declared.items()) |*flag, b| {
        var buffer: [96]u8 = undefined;
        flag.* = allocator.dupe(u8, perf_budget.flag(&buffer, declaredBudget(b))) catch outOfMemory();
    }
    return flags;
}

fn goalInventoryError(err: goals.Error, name: []const u8) noreturn {
    var buffer: [512]u8 = undefined;
    writeErr(goals.describe(&buffer, err, name));
    std.c._exit(2);
}

fn prepareGoals(allocator: std.mem.Allocator) ![]const []const u8 {
    loadGoals();
    const names = try allocator.alloc([]const u8, goal_tracker.count);
    for (names, 0..) |*name, index| name.* = try allocator.dupe(u8, goal_tracker.name(index));
    return names;
}

/// Make a goal's first reach new coverage, so libFuzzer keeps that input.
///
/// libFuzzer treats each registered counter region as one module of inline
/// 8-bit counters and requires a PC table of the same length beside it. It
/// clears every region before an input and reads it after, so a byte set while
/// an input runs is a feature of that input, and a feature seen for the first
/// time adds the input to the corpus. Both entry points are libFuzzer's public
/// sanitizer-coverage interface on every target, which is why this needs no
/// linker section and no change to libfuzzer.a. A target that declares no
/// goal registers nothing, and its coverage is exactly what it was.
fn registerGoalCoverage() void {
    const count = goal_tracker.count;
    if (count == 0) return;
    for (goal_pcs[0..count], 0..) |*entry, index| {
        // The table's first entry must be a function entry; the rest are
        // blocks of it. The addresses are never executed or dereferenced.
        entry.* = .{ @intFromPtr(&goal_tracker.counters[index]), @intFromBool(index == 0) };
    }
    const counters: [*]u8 = &goal_tracker.counters;
    const pcs: [*]const usize = @ptrCast(&goal_pcs);
    __sanitizer_cov_8bit_counters_init(counters, counters + count);
    __sanitizer_cov_pcs_init(pcs, pcs + 2 * count);
}

fn showInput(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    const shown = abi.roc_star_show(heldTarget(), selected_target, makeInput(input));
    defer shown.decref(&roc_host);
    return allocator.dupe(u8, shown.asSlice());
}

fn bindSharedEngine() void {
    if (quality.sharedObservation(observation.Engine)) |shared| {
        const live_allocs = engine.live_allocs;
        const live_bytes = engine.live_bytes;
        shared.* = .{};
        shared.reset(live_allocs, live_bytes);
        engine = shared;
    }
}

fn originalSnapshot(allocator: std.mem.Allocator, storage: []align(64) const u8) ![]const u8 {
    if (storage.len < @sizeOf(observation.Engine)) return error.InvalidObservationStorage;
    const original: *const observation.Engine = @ptrCast(@alignCast(storage.ptr));
    return original.traceJson(allocator);
}

fn runOne(allocator: std.mem.Allocator, input: []const u8, capture: quality.Capture) !quality.WorkerResult {
    bindSharedEngine();
    standalone_worker = true;
    crash_probe.beginInput();
    loadGoals();
    current_input_ptr = if (input.len > 0) input.ptr else null;
    current_input_len = input.len;
    quality.healthAttempt(input);
    engine.reset(engine.live_allocs, engine.live_bytes);
    goal_tracker.begin();
    quality.healthObservationReady();
    const live_before = physical_live_allocs;
    const bytes_before = physical_live_bytes;
    const measured = runInput(input);
    const status = measured.status;
    if (quality.workerLeakDetection() and (physical_live_allocs > live_before or physical_live_bytes > bytes_before)) {
        reportLeak(physical_live_allocs -| live_before, physical_live_bytes -| bytes_before);
    }
    if (status == 0) perf.enforce(input, measured.costs);
    quality.healthFinishStatus(status);
    // Only a kept input reaches a goal: a rejected one is outside the domain.
    const reached = try allocator.alloc([]const u8, if (status == 0) goal_tracker.reached().len else 0);
    for (reached, 0..) |*name, index| name.* = goal_tracker.name(goal_tracker.reached()[index]);
    return .{
        .accepted = status == 0,
        .reject_reason = quality.RejectReason.fromStatus(status),
        .metric_valid = engine.complete() and (status != 0 or engine.region_count > 0),
        .trace_rules_passed = engine.trace_rules_passed,
        .capture_complete = engine.capture_complete,
        .observations_json = try engine.observationsJson(allocator),
        .diagnostics_json = if (capture == .detailed) try engine.traceJson(allocator) else null,
        .goals_declared = goal_tracker.count,
        .goals_reached = reached,
    };
}

/// One call into Roc, measured when a budget or search asked for costs.
/// Exploration, replay and every saved input run through here, so they agree
/// that a rejected input breaks no trace rule.
fn runInput(input: []const u8) perf.Measured {
    // Every command times the same work: this call, with what the host does in it.
    memory_limit.begin(physical_live_bytes);
    defer memory_limit.end();
    time_limit.begin();
    defer time_limit.end();
    const measured: perf.Measured = if (perf.enabled)
        perf.measuredRun(makeInput(input))
    else
        .{ .status = abi.roc_star_run(heldTarget(), selected_target, makeInput(input)), .costs = .{} };
    if (measured.status != 0) engine.reject();
    return measured;
}

fn perfRunRoc(list: abi.RocListWith(u8, false)) u8 {
    return abi.roc_star_run(heldTarget(), selected_target, list);
}

fn perfTargetName(buffer: []u8) []const u8 {
    const name = abi.roc_star_name(heldTarget(), selected_target);
    defer name.decref(&roc_host);
    const len = @min(name.asSlice().len, buffer.len);
    @memcpy(buffer[0..len], name.asSlice()[0..len]);
    return buffer[0..len];
}

fn profileReset() void {
    engine.reset(engine.live_allocs, engine.live_bytes);
    goal_tracker.begin();
}

fn profileCounters() profile_command.Counters {
    return .{ .allocs = g_alloc_count, .requested_bytes = g_requested_bytes };
}

/// `TARGET profile ...` runs in this process without libFuzzer or quality
/// workers; see src/perf/profile_command.zig.
fn dispatchProfile(argc: *c_int, argv: *[*][*:0]u8) void {
    if (argc.* < 2 or !std.mem.eql(u8, std.mem.span(argv.*[1]), "profile")) return;
    const name = abi.roc_star_name(heldTarget(), selected_target);
    var buffer: [1024]u8 = undefined;
    const len = @min(name.asSlice().len, buffer.len);
    @memcpy(buffer[0..len], name.asSlice()[0..len]);
    name.decref(&roc_host);
    profile_command.run(@intCast(argc.*), argv.*, .{
        .target_name = buffer[0..len],
        .selected = selected_target,
        .held_target = &heldTarget,
        .reset = &profileReset,
        .make_input = &makeInput,
        .examples = &prepareExamples,
        .counters = &profileCounters,
        .show = &showInput,
    });
}

fn pairedTargetName(allocator: std.mem.Allocator) ![]const u8 {
    const paired = abi.roc_star_paired_target(heldTarget(), selected_target);
    defer paired.decref(&roc_host);
    return allocator.dupe(u8, paired.asSlice());
}

/// The bench kind of a suite member, from its `kind` field; null for a
/// property.
fn benchKind(index: u64) ?bench_command.Kind {
    return switch (abi.roc_star_kind(heldTarget(), index)) {
        .property, .trace, .model_explore, .model_mutants, .fuzz_mutants, .solve => null,
        .workload => .workload,
        .scenario => .scenario,
    };
}

/// A trace target is a property to the suite, which checks its declared
/// recordings; `isTrace` tells the two apart.
fn suiteKind(index: u64) suite.Kind {
    return switch (abi.roc_star_kind(heldTarget(), index)) {
        .property, .trace => .fuzz,
        .fuzz_mutants => .fuzz_mutants,
        .model_explore => .model_explore,
        .model_mutants => .model_mutants,
        .solve => .solve,
        .workload => .bench_workload,
        .scenario => .bench_scenario,
    };
}

/// Whether the target's input is a recording of a run (`Model.trace_target`).
fn isTrace(index: u64) bool {
    return abi.roc_star_kind(heldTarget(), index) == .trace;
}

/// A trace target's input is a recording, so the commands that generate or
/// reduce inputs refuse it and name the commands that check a recording.
/// The commands that run inputs they are given, and the workers those
/// commands start, go on.
fn refuseTraceCampaign(argc: c_int, argv: [*][*:0]u8) void {
    if (!isTrace(selected_target)) return;
    const first: ?[]const u8 = if (argc >= 2) std.mem.span(argv[1]) else null;
    // No command, or an option in its place, is `run`.
    const command: []const u8 = if (first) |word| (if (std.mem.startsWith(u8, word, "--") and !std.mem.eql(u8, word, "--help")) "run" else word) else "run";
    const allowed = [_][]const u8{ "check", "accept", "examples", "show", "replay", "validate", "measure", "retain", "profile", "cost", "help", "--help", "-h" };
    for (allowed) |a| if (std.mem.eql(u8, command, a)) return;
    // A command's own help is printed whatever the target.
    if (argc > 2) {
        for (2..@as(usize, @intCast(argc))) |i| {
            const arg = std.mem.span(argv[i]);
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return;
        }
    }
    // The workers of the commands above. The worker of a campaign is refused
    // with it.
    if (std.mem.startsWith(u8, command, "__") and !std.mem.eql(u8, command, "__quality-explore")) return;
    const raw = std.mem.startsWith(u8, command, "-") or std.mem.startsWith(u8, command, "__");
    const name = std.mem.sliceTo(&selected_name, 0);
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const a = arena.allocator();
    const what: []const u8 = if (raw) "raw libFuzzer mode" else command;
    const Next = struct { label: []const u8, arguments: []const []const u8 };
    const next = [_]Next{
        .{ .label = "check the recordings a query makes from a database", .arguments = &.{ "validate", "DB", "--query-file=QUERY.sql" } },
        .{ .label = "check one recording", .arguments = &.{ "replay", "FILE" } },
        .{ .label = "list one recording's events, without a verdict", .arguments = &.{ "show", "FILE" } },
        .{ .label = "check the declared example recordings", .arguments = &.{"check"} },
    };
    const said = "it is a trace target, whose input is a recording of a run";
    if (agent.enabled) {
        var doc = agent.Doc.init(a);
        doc.p("# roc-star {s}: {s}\n", .{ what, name });
        doc.p("verdict: refused (exit 2): {s}; nothing was generated or checked\n", .{said});
        doc.section("Next commands");
        for (next, 0..) |one, i| {
            const flags: []const []const u8 = if (i == 2) &.{} else &.{agent.flag};
            doc.command(one.label, quality.agentCommand(a, name, std.mem.concat(a, []const u8, &.{ one.arguments, flags }) catch outOfMemory()));
        }
        doc.emit();
        std.c._exit(2);
    }
    writeErr(std.fmt.allocPrint(a, "{s} refused {s}: {s}, so there is nothing to generate or reduce.\nCheck a recording instead:\n", .{ what, name, said }) catch outOfMemory());
    for (next) |one| writeErr(std.fmt.allocPrint(a, "  {s}: {s}\n", .{ one.label, quality.agentCommand(a, name, one.arguments) }) catch outOfMemory());
    std.c._exit(2);
}

fn dispatchSuite(argc: *c_int, argv: *[*][*:0]u8) void {
    if (argc.* < 2) return;
    const command = std.mem.span(argv.*[1]);
    if (std.mem.eql(u8, command, "__suite_worker")) {
        if (argc.* < 3) selectionError("missing suite worker command");
        suite_wire.attach() catch selectionError("cannot attach suite telemetry");
        if (setenv("ROC_STAR_SUITE_REPORTER", "1", 1) != 0) selectionError("cannot enable suite telemetry");
        syncZigGlobalEnviron();
        const count: usize = @intCast(argc.*);
        std.mem.copyForwards([*:0]u8, argv.*[1 .. count - 1], argv.*[2..count]);
        argc.* -= 1;
    } else if (std.mem.eql(u8, command, "suite")) {
        initHost();
        suite.run(@intCast(argc.*), argv.*, .{
            .count = &benchTargetCount,
            .name = &benchName,
            .kind = &suiteKind,
            .recorded = &isTrace,
            .instrumented = coverage.built() > 0,
            .mutant_count = &suiteMutantCount,
            .mutant_name = &suiteMutantName,
            .mutant_seconds = &suiteMutantSeconds,
            .paired_target = &suitePairedTarget,
            .budgets = &suiteBudgets,
        });
    } else if (std.mem.eql(u8, command, "report")) {
        recorded_commands.serving_target = &hasTarget;
        suite.reportSaved(@intCast(argc.*), argv.*);
    } else if (std.mem.eql(u8, command, "serve")) {
        recorded_commands.serving_target = &hasTarget;
        suite.serveSaved(@intCast(argc.*), argv.*, false);
    } else if (std.mem.eql(u8, command, "__suite_live")) {
        recorded_commands.serving_target = &hasTarget;
        suite.serveSaved(@intCast(argc.*), argv.*, true);
    } else if (std.mem.eql(u8, command, "__suite_probe")) {
        suite.probeCli(@intCast(argc.*), argv.*);
    }
}

/// `replay`, `show`, `minimize` and `retain` take their input from a suite
/// recording too: `DATABASE --finding=N`. Turn that into the same command on
/// a file, before the target is built under the recording's lowering policy.
fn takeRecordedInput(argc: *c_int, argv: *[*][*:0]u8) void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const arena = arena_state.allocator();
    const count: usize = @intCast(argc.*);
    if (count < 3) return;
    const given = arena.alloc([]const u8, count - 1) catch outOfMemory();
    for (given, 1..) |*arg, i| arg.* = std.mem.span(argv.*[i]);
    const threaded = std.Io.Threaded.global_single_threaded;
    threaded.allocator = std.heap.c_allocator;
    const program = std.process.executablePathAlloc(threaded.io(), arena) catch executable_name;
    const resolved = (recorded_commands.resolve(arena, threaded.io(), given, program) catch |err| {
        writeErr("roc-star: ");
        writeErr(if (err == error.Refused) recorded_commands.problem else @errorName(err));
        writeErr("\n");
        std.c._exit(2);
    }) orelse return;

    const next = std.heap.c_allocator.alloc([*:0]u8, resolved.arguments.len + 1) catch outOfMemory();
    next[0] = argv.*[0];
    for (next[1..], resolved.arguments) |*to, from| to.* = (std.heap.c_allocator.dupeSentinel(u8, from, 0) catch outOfMemory()).ptr;
    argv.* = next.ptr;
    argc.* = @intCast(next.len);

    if (resolved.same_program == false) writeErr("roc-star: note: this program is not the one that made the recording\n");
    if (resolved.policy) |name| if (parseLoweringPolicy(name)) |policy| if (policy != g_lowering_policy) {
        if (getenv("ROC_STAR_POLICY") != null) {
            writeErr("roc-star: note: the input was recorded with --policy=");
            writeErr(name);
            writeErr(", not the policy given now\n");
        } else {
            g_lowering_policy = policy;
            if (setenv("ROC_STAR_POLICY", loweringPolicyName(policy).ptr, 1) != 0) selectionError("cannot pass lowering policy to workers");
            syncZigGlobalEnviron();
        }
    };
    quality.setFromRecording(.{
        .invocation = given,
        .original = resolved.original,
        .doubt = if (resolved.finding) |finding| finding.beyond_replay orelse if (resolved.same_program == true)
            "the input passed in the same program that failed on it, so the failure does not happen on every run and this is no evidence of a fix"
        else
            null else null,
    });
}

fn hasTarget(wanted: []const u8) bool {
    initHost();
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    for (0..@intCast(benchTargetCount())) |i| if (std.mem.eql(u8, benchName(arena.allocator(), i), wanted)) return true;
    return false;
}

fn dispatchCrashProbe(argc: c_int, argv: [*][*:0]u8) void {
    if (argc < 2 or !std.mem.eql(u8, std.mem.span(argv[1]), "__crash_probe")) return;
    var frame_path: ?[]const u8 = null;
    var status_path: ?[]const u8 = null;
    var i: usize = 2;
    const count: usize = @intCast(argc);
    while (i < count) : (i += 1) {
        const arg = std.mem.span(argv[i]);
        if (std.mem.startsWith(u8, arg, "--probe-frame=")) {
            frame_path = arg["--probe-frame=".len..];
        } else if (std.mem.startsWith(u8, arg, "--probe-status=")) {
            status_path = arg["--probe-status=".len..];
        } else {
            selectionError("unknown __crash_probe argument");
        }
    }
    const fp = frame_path orelse selectionError("missing --probe-frame for __crash_probe");
    const sp = status_path orelse selectionError("missing --probe-status for __crash_probe");
    if (fp.len == 0 or sp.len == 0) selectionError("empty path argument for __crash_probe");

    const allocator = std.heap.c_allocator;
    const max_frame = crash_probe.frame_header_size + crash_probe.max_tag_bytes + crash_probe.max_expected_bytes + quality.max_recording_len + crash_probe.hard_max_probes;
    const raw = crash_probe.readFrameFile(allocator, fp, max_frame) catch {
        writeErr("[roc-star crash probe] cannot read probe frame\n");
        std.c._exit(crash_probe.exit_nondeterminism);
    };
    const frame = crash_probe.decodeFrame(raw, quality.max_recording_len) catch {
        writeErr("[roc-star crash probe] invalid RCP1 probe frame\n");
        std.c._exit(crash_probe.exit_nondeterminism);
    };
    const status_fd = crash_probe.openStatusFd(sp) catch {
        writeErr("[roc-star crash probe] cannot open probe status file\n");
        std.c._exit(crash_probe.exit_nondeterminism);
    };
    standalone_worker = true;
    current_input_ptr = if (frame.input.len > 0) frame.input.ptr else null;
    current_input_len = frame.input.len;
    engine.reset(engine.live_allocs, engine.live_bytes);
    crash_probe.enterReexecChild(frame, status_fd);
    _ = abi.roc_star_run(heldTarget(), selected_target, makeInput(frame.input));
    crash_probe.reexecDidNotReachTarget();
}

fn dispatchVerification(argc: c_int, argv: [*][*:0]u8) void {
    const suite_worker = argc >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "__suite_verify");
    const kind = suiteKind(selected_target);
    if (kind != .solve and kind != .model_explore) {
        if (suite_worker) selectionError(if (kind == .model_mutants or kind == .fuzz_mutants) "mutant targets require --mutant=SLOT" else "expected a Model or Solve target");
        return;
    }
    if (suite_worker) {
        if (!suite_wire.active()) selectionError("use TARGET suite --target=NAME to run a Model or Solve target");
    } else if (argc >= 2) {
        const cmd = std.mem.span(argv[1]);
        if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
            printHelp();
            std.c._exit(0);
        }
        if (!std.mem.startsWith(u8, cmd, "-") and !std.mem.eql(u8, cmd, "check") and !std.mem.eql(u8, cmd, "run")) {
            selectionError("standalone Model or Solve targets support only `check` or `run`");
        }
    }
    var health_path: ?[]const u8 = null;
    var certify = if (getenv("ROC_STAR_SOLVE_CERTIFY")) |val| std.mem.eql(u8, std.mem.span(val), "1") else false;
    const arg_start: usize = if (argc >= 2 and !std.mem.startsWith(u8, std.mem.span(argv[1]), "-")) 2 else 1;
    if (argc > arg_start) {
        for (arg_start..@as(usize, @intCast(argc))) |i| {
            const arg = std.mem.span(argv[i]);
            if (std.mem.eql(u8, arg, "--certify")) {
                certify = true;
            } else if (std.mem.startsWith(u8, arg, "--health=")) {
                if (arg.len > 9) health_path = arg[9..];
            } else if (suite_worker and std.mem.startsWith(u8, arg, "--time-limit=")) {
                time_limit.set(std.fmt.parseUnsigned(u64, arg[13..], 10) catch selectionError("invalid time limit"));
            } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return;
            } else if (!std.mem.startsWith(u8, arg, "-")) {
                health_path = arg;
            } else if (!suite_worker) {
                selectionError("unknown option for standalone Model or Solve target; expected `check` or `run` with optional `--certify` or `--health=PATH`");
            }
        }
    }
    if (health_path == null) {
        if (getenv("ROC_STAR_HEALTH_PATH")) |env_path| {
            const path = std.mem.span(env_path);
            if (path.len > 0) health_path = path;
        }
    }
    if (health_path) |path| {
        quality.attachHealth(path) catch selectionError("cannot attach verification health");
    }
    standalone_worker = true;
    if (!suite_worker) {
        const arena = std.heap.c_allocator.create(std.heap.ArenaAllocator) catch outOfMemory();
        arena.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        standalone_evidence = .{ .arena = arena.allocator() };
        suite_wire.observer = &observeStandalone;
    }
    time_limit.begin();
    const status = abi.roc_star_run(heldTarget(), selected_target, if (certify) makeInput(&.{1}) else makeInput(&.{}));
    time_limit.end();
    finishVerification(status);
}

/// The proof's compiled function that is running on a counterexample, as
/// `{"code": ..., "before": ...}`.
var replaying: ?[]const u8 = null;

/// A crash in that function is evidence about it. The proof has failed and is
/// recorded already, so its finding stands.
fn endReplay(said: []const u8) void {
    const payload = replaying orelse return;
    replaying = null;
    const a = std.heap.c_allocator;
    const Replay = struct { code: []const u8, before: []const u8 };
    const replay = std.json.parseFromSliceLeaky(Replay, a, payload, .{}) catch outOfMemory();
    const text = std.unicode.fmtUtf8(said);
    const note = std.json.Stringify.valueAlloc(a, .{
        .severity = "caveat",
        .code = replay.code,
        .trust_level = "full",
        .message = std.fmt.allocPrint(a, "{s}{f}", .{ replay.before, text }) catch outOfMemory(),
    }, .{}) catch outOfMemory();
    suite_wire.emitRaw(.worker_note, note);
    finishVerification(2);
}

fn finishVerification(status: u8) noreturn {
    const exit_code: u8 = if (status == 0 or status == 4) 0 else if (status == 3) 2 else 1;
    if (suite_wire.active()) {
        suite_wire.emit(.verdict, status);
    } else {
        printStandaloneVerdict(switch (status) {
            0, 4 => .passed,
            1 => .inconclusive,
            3 => .@"error",
            else => .failed,
        }, null);
        if (status == 4) writeErr("The search held up to its bound, and did not cover every state.\n");
    }
    std.c._exit(exit_code);
}

/// What a Model or Solve target outside a suite has shown so far.
var standalone_evidence: ?verdicts.Evidence = null;

fn observeStandalone(tag: suite_wire.Tag, payload: []const u8) void {
    if (standalone_evidence) |*evidence| evidence.observe(tag, payload);
}

/// The verdict on stdout, and on stderr a command that keeps the evidence.
fn printStandaloneVerdict(verdict: verdicts.Verdict, ended_by: ?[]const u8) void {
    const evidence = standalone_evidence orelse return;
    standalone_evidence = null;
    const a = evidence.arena;
    const name = std.mem.sliceTo(&selected_name, 0);
    const why = ended_by orelse evidence.why() orelse switch (verdict) {
        .inconclusive => "The search ended before it could decide",
        else => "The run ended without saying why",
    };
    verdicts.say(verdicts.format(a, name, verdict, why, evidence.input()) catch outOfMemory());
    if (evidence.not_judged) |message| {
        writeErr(message);
        writeErr("\n");
    }
    if (verdict == .passed) return;
    writeErr("Next:\n  record the evidence and open it: ");
    writeErr(commands.line(a, &.{ executable_name, "suite", commands.targetOption(a, name), "--serve" }));
    writeErr("\n");
}

fn benchTargetCount() u64 {
    return abi.roc_star_target_count(heldTarget());
}

fn benchName(allocator: std.mem.Allocator, index: u64) []const u8 {
    const name = abi.roc_star_name(heldTarget(), index);
    defer name.decref(&roc_host);
    return allocator.dupe(u8, name.asSlice()) catch outOfMemory();
}

fn suiteMutantCount(index: u64) u64 {
    return abi.roc_star_mutant_count(heldTarget(), index);
}

fn suiteMutantName(allocator: std.mem.Allocator, index: u64, slot: u64) []const u8 {
    const name = abi.roc_star_mutant_name(heldTarget(), index, slot);
    defer name.decref(&roc_host);
    return allocator.dupe(u8, name.asSlice()) catch outOfMemory();
}

fn suiteMutantSeconds(index: u64) u64 {
    return abi.roc_star_mutant_seconds(heldTarget(), index);
}

fn suitePairedTarget(allocator: std.mem.Allocator, index: u64) []const u8 {
    const name = abi.roc_star_paired_target(heldTarget(), index);
    defer name.decref(&roc_host);
    return allocator.dupe(u8, name.asSlice()) catch outOfMemory();
}

/// A workload's plan: its encoded cases, its growth ceiling and what its
/// growth is fitted against, copied out of Roc.
fn benchPlan(allocator: std.mem.Allocator, index: u64) bench_command.Plan {
    const plan = abi.roc_star_plan(heldTarget(), index);
    defer plan.decref(&roc_host);
    const cases = allocator.alloc([]const u8, plan.cases.items().len) catch outOfMemory();
    for (plan.cases.items(), 0..) |case, i| {
        cases[i] = allocator.dupe(u8, case.items()) catch outOfMemory();
    }
    const G = @TypeOf(plan.max_growth.tag);
    const ceiling: ?bench_command.Ceiling = switch (plan.max_growth.tag) {
        G.Unlimited => null,
        G.Constant => .{ .shape = .constant },
        G.Logarithmic => .{ .shape = .logarithmic },
        G.Linear => .{ .shape = .linear },
        G.NLogN => .{ .shape = .n_log_n },
        G.Quadratic => .{ .shape = .quadratic },
        G.Cubic => .{ .shape = .cubic },
        G.Power => .{ .shape = .power, .power = plan.max_growth.payload_power() },
        G.Exponential => .{ .shape = .exponential },
    };
    const M = @TypeOf(plan.measure);
    return .{ .cases = cases, .max_growth = ceiling, .measure = switch (plan.measure) {
        M.case => .case,
        M.input => .input,
        M.output => .output,
    } };
}

/// One run of an empty workload through the same measured region.
fn benchFloorRun() void {
    _ = abi.roc_star_bench_floor();
}

/// `TARGET bench ...` runs before target selection: it runs every workload
/// of a suite, or the ones named (`--target=NAME` names one too).
fn dispatchBench(argc: *c_int, argv: *[*][*:0]u8) void {
    const count: usize = @intCast(argc.*);
    if (count < 2) return;
    var at: usize = 1;
    while (at < count and std.mem.startsWith(u8, std.mem.span(argv.*[at]), "--target=")) at += 1;
    if (at >= count or !std.mem.eql(u8, std.mem.span(argv.*[at]), "bench")) return;
    // Put the command first; selectors before it become workload names.
    var i = at;
    while (i > 1) : (i -= 1) {
        const tmp = argv.*[i];
        argv.*[i] = argv.*[i - 1];
        argv.*[i - 1] = tmp;
    }
    bench_command.run(count, argv.*, .{
        .hold = &benchHold,
        .target_count = &benchTargetCount,
        .name = &benchName,
        .kind = &benchKind,
        .plan = &benchPlan,
        .floor_run = &benchFloorRun,
        .held_target = &heldTarget,
        .reset = &profileReset,
        .make_input = &makeInput,
    });
}

/// What Roc held before the case began, and what the case may hold.
var bench_held_before: u64 = 0;
var bench_limit: u64 = 0;

fn benchHold(bytes: u64) void {
    bench_held_before = physical_live_bytes;
    bench_limit = bytes;
    memory_limit.stopAt(physical_live_bytes, physical_live_bytes +| bytes, &benchOverLimit);
}

fn benchOverLimit(held: u64) void {
    var buffer: [200]u8 = undefined;
    writeErr(std.fmt.bufPrint(&buffer, memory_limit.mark ++ "Roc held {d} bytes at once for this case, its input included, over the limit of {d} bytes (--memory-limit)\n", .{ held - bench_held_before, bench_limit }) catch unreachable);
    finishRocFailure();
}

/// The Bench workloads among the selected targets. They have no property, so a
/// command that checks says that it left them out.
var workloads: std.ArrayList(verdicts.Nothing) = .empty;

fn addWorkload(name: []const u8, kind: bench_command.Kind) void {
    const a = std.heap.c_allocator;
    const reason = std.fmt.allocPrint(a, "it is a bench {s}, not a property; measure it with `bench`", .{@tagName(kind)}) catch outOfMemory();
    workloads.append(a, .{ .target = a.dupe(u8, name) catch outOfMemory(), .reason = reason }) catch outOfMemory();
}

/// Whether the command checks or searches a property. Without a command, or
/// with an option in its place, it is `run`.
fn isCampaign(argc: c_int, argv: [*][*:0]u8) bool {
    const command: []const u8 = if (argc >= 2) std.mem.span(argv[1]) else "run";
    for ([_][]const u8{ "run", "check", "accept", "explore" }) |c| if (std.mem.eql(u8, command, c)) return true;
    return std.mem.startsWith(u8, command, "--");
}

/// A Bench workload has no property to check. A campaign command says that it
/// has nothing to check (see `dispatchQuality`), so a loop over a suite's
/// members keeps working; an input command refuses.
fn refuseBenchTargets(argc: c_int, argv: [*][*:0]u8) void {
    const command: []const u8 = if (argc >= 2) std.mem.span(argv[1]) else "run";
    const kind = benchKind(selected_target) orelse return;
    const allowed = [_][]const u8{ "examples", "show", "help", "--help", "-h" };
    for (allowed) |a| if (std.mem.eql(u8, command, a)) return;
    // A command's own help is printed whatever the target.
    if (argc > 2) for (2..@as(usize, @intCast(argc))) |i| {
        const arg = std.mem.span(argv[i]);
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return;
    };
    // libFuzzer worker protocol and raw flags are never a user's command.
    if (std.mem.startsWith(u8, command, "__") or (std.mem.startsWith(u8, command, "-") and !std.mem.startsWith(u8, command, "--"))) return;
    const name = std.mem.sliceTo(&selected_name, 0);
    if (isCampaign(argc, argv)) {
        if (workloads.items.len == 0) addWorkload(name, kind);
        return;
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const a = arena.allocator();
    const what = std.fmt.allocPrint(a, "it is a bench {s}, not a property", .{@tagName(kind)}) catch outOfMemory();
    if (agent.enabled) {
        var doc = agent.Doc.init(a);
        doc.p("# roc-star {s}: {s}\n", .{ command, name });
        doc.p("verdict: error (exit 2): {s}\n", .{what});
        doc.section("Next commands");
        doc.command("measure it", commands.line(a, &.{ executable_name, "bench", name, "--agent" }));
        doc.emit();
        std.c._exit(2);
    }
    writeErr(std.fmt.allocPrint(a, "{s} refused {s}: {s}\nMeasure it: {s}\n", .{ command, name, what, commands.line(a, &.{ executable_name, "bench", name }) }) catch outOfMemory());
    std.c._exit(2);
}

fn dispatchQuality(argc: *c_int, argv: *[*][*:0]u8) void {
    const name = abi.roc_star_name(heldTarget(), selected_target);
    var buffer: [1024]u8 = undefined;
    const len = name.asSlice().len;
    if (len > buffer.len) {
        name.decref(&roc_host);
        writeErr("target name is too long\n");
        std.c._exit(2);
    }
    @memcpy(buffer[0..len], name.asSlice());
    name.decref(&roc_host);
    // `validate` reads another program's database, then supervises the same
    // worker `replay` does; see src/trace_validate.zig.
    if (argc.* >= 2 and std.mem.eql(u8, std.mem.span(argv.*[1]), "validate")) trace_validate.run(@intCast(argc.*), argv.*, buffer[0..len]);
    _ = quality.dispatch(@intCast(argc.*), argv.*, buffer[0..len], .{
        .prepare_examples = &prepareExamples,
        .prepare_goals = &prepareGoals,
        .show = &showInput,
        .run_one = &runOne,
        .original_snapshot = &originalSnapshot,
        .paired_target = &pairedTargetName,
        .unchecked = workloads.items,
        .checks = benchKind(selected_target) == null,
    });
    if (argc.* >= 3 and std.mem.eql(u8, std.mem.span(argv.*[1]), "__quality-explore")) {
        bindSharedEngine();
        argv.*[1] = mutableLiteral("explore");
        var i: usize = 2;
        const count: usize = @intCast(argc.*);
        while (i + 1 < count) : (i += 1) argv.*[i] = argv.*[i + 1];
        argc.* -= 1;
    }
}

fn printHelp() void {
    writeOut("roc-star: pure quality checks for ");
    printName();
    writeOut(
        \\
        \\  TARGET [run] [CORPUS] [OPTION...]  check examples and baseline, then explore
        \\  TARGET check [OPTION...]           check each declared example once
        \\  TARGET accept [OPTION...]          accept allocation observations as ceilings; lowers them only
        \\  TARGET explore [CORPUS] [OPTION...] explore with coverage feedback
        \\  TARGET examples                    list declared examples
        \\  TARGET show INPUT                  render a decoded representative
        \\  TARGET replay INPUT [--detailed]    reproduce with optional logical trace
        \\  TARGET validate DATABASE.sqlite... (--query-file=FILE.sql | --query=SQL) [--integrity=SQL]
        \\                                     check recordings in other programs' SQLite databases:
        \\                                     each row the query returns is one JSON line of a recording,
        \\                                     and a `trace` column separates several recordings. Each
        \\                                     database must say whether its recording is whole
        \\                                     (trace_integrity, or --integrity=SQL). Names the goals each
        \\                                     recording reached (--detailed: and missed); exit 1 when a
        \\                                     recording is rejected, incomplete or unreadable
        \\  TARGET show|replay|minimize|retain RESULTS.sqlite --finding=N
        \\                                     the same, on the input of a finding in a suite recording;
        \\                                     --witness=N --target=NAME takes any other recorded input
        \\  TARGET measure INPUT               collect named allocation observations
        \\  TARGET retain INPUT --name NAME --output DIR  preserve original witness
        \\  TARGET minimize INPUT OUTPUT [OPTIONS] minimize within the campaign budget
        \\  TARGET reduce-corpus INPUT OUTPUT  retain a coverage corpus
        \\  TARGET profile [PATH...] [--time=SECONDS] [--iterations=N] [--output=DIR] [--interval-us=N] [--serve]
        \\                                     profile CPU, allocations and coverage over examples and a corpus
        \\  TARGET cost [PATH...] [--runs=N]   measure the cost of saved inputs (default .roc-star/worst)
        \\  TARGET bench [WORKLOAD...] [--time=SECONDS] [--sizes=...] [--list] [--fail-on=...] [--output=DIR] [--serve]
        \\                                     measure Bench workloads: per-case statistics, profiles, growth;
        \\                                     exit 1 when a cost grows faster than its declared max_growth
        \\                                     (profile, bench --serve [--port=N] [--no-open]: then serve the
        \\                                     interactive report on 127.0.0.1; bench re-runs workloads from it)
        \\  TARGET suite [--db=PATH] [--only=DISCIPLINES] [--target=NAME] [--serve] [--agent]
        \\                                     run the suite in series and record evidence in SQLite
        \\  TARGET report RESULTS.sqlite [--agent] [--format=json|md] [--target=NAME]
        \\                                     render a saved suite database for an agent or script
        \\  TARGET report NEW.sqlite --against=OLD.sqlite [--fail-on=loss]
        \\                                     list what a suite no longer checks compared with an earlier recording
        \\  TARGET serve RESULTS.sqlite [--port=N] [--no-open]
        \\                                     open a saved suite report
        \\  TARGET raw [LIBFUZZER_ARG...]       advanced native controls
        \\
        \\Performance (worst-case search and budgets; a --fuzz build):
        \\  --maximize=METRIC[,METRIC...]  explore/run: hunt for the most expensive input; METRIC is
        \\                      instructions, allocs, alloc-bytes, peak-live-bytes, realloc-moved-bytes,
        \\                      stack-bytes or ns, optionally METRIC-per-byte, or all
        \\  --per-byte          also maximize each metric per input byte
        \\  --worst-dir=DIR     where the worst input per metric is kept (default: .roc-star/worst)
        \\  --cost-feedback=off record the worst inputs without steering the search by cost
        \\  --max-METRIC=N, --max-METRIC-per-byte=N  fail any kept input that costs more
        \\  --per-byte-floor=N  per-byte costs divide by at least N bytes (default: 32)
        \\  --max-growth=METRIC:EXPONENT  explore: fail if the worst input of each size grows faster
        \\  --keep-cost=METRIC[:PERCENT]  minimize: keep at least PERCENT (default 90) of the cost
        \\
        \\  --target=NAME       select one property from a suite
        \\  --list-targets      list independently selectable properties
        \\  --baseline=PATH     override <target-name>_baseline.json in the working directory
        \\  --profile=NAME      select the named allocation profile (default: default)
        \\  --policy=MODE       lowering policy reported by Star.lowering_policy!:
        \\                      lss-speed (default), lss-dev, boxy-speed, boxy-dev
        \\                      (also ROC_STAR_POLICY)
        \\  --crash-probes=MODE crash-contract isolation: auto (default), fork, or reexec
        \\                      (also ROC_STAR_CRASH_PROBE_MODE)
        \\  --max-crash-probes=N max crash probes per input (default: 64, max: 256)
        \\  --crash-probe-timeout-ms=MS per-probe timeout in milliseconds (default: 2000)
        \\  --require-crash-probes exit 2 when passed to explore or run
        \\  --report-dir=DIR    write one report and original-run evidence to an empty directory
        \\  --time=SECONDS      campaign budget (default: 60; exploration 0: unbounded)
        \\  --runs=COUNT        bound exploration by executions
        \\  --timeout=SECONDS   processor time one input may use (default: 10)
        \\  --max-input-size=BYTES  input size bound
        \\  --memory-limit=MB   process memory limit
        \\  --dictionary=FILE   mutation tokens
        \\  --seed=NUMBER       exploration seed
        \\  --no-detect-leaks   disable the invocation leak check
        \\  --allow-unreached-goals  report unreached goals without failing the run
        \\  --allow-increase    accept: also raise allocation ceilings the observations exceed
        \\  --detailed          record bounded logical traces
        \\  --agent             print one compact Markdown report on stdout for a coding agent, for
        \\                      check, accept, run, explore, replay, validate, minimize, reduce-corpus,
        \\                      profile, bench and cost (also ROC_STAR_AGENT=1); files and exit codes do
        \\                      not change
        \\
    );
}

fn mutableLiteral(comptime value: [:0]const u8) [*:0]u8 {
    return @constCast(value.ptr);
}

fn setTranslatedArgs(argc: *c_int, argv: *[*][*:0]u8, count: usize) void {
    argc.* = @intCast(count);
    argv.* = translated_argv[0..count].ptr;
}

fn pushArg(count: *usize, value: [*:0]u8) void {
    if (count.* == max_args) {
        writeErr("too many command-line arguments\n");
        std.c._exit(2);
    }
    translated_argv[count.*] = value;
    count.* += 1;
}

fn pushTranslatedArg(count: *usize, buffer: []u8, native_prefix: []const u8, value: []const u8) void {
    const translated = std.mem.printSentinel(buffer, "{s}{s}", .{ native_prefix, value }, 0) catch {
        writeErr("command-line option is too long\n");
        std.c._exit(2);
    };
    pushArg(count, translated.ptr);
}

/// Hold each input to `seconds` of processor time, and set libFuzzer's own
/// limit, which goes by the clock, so far beyond that it decides nothing.
fn pushTimeLimit(count: *usize, seconds: []const u8) void {
    const limit = std.fmt.parseUnsigned(u32, seconds, 10) catch selectionError("the time limit needs a whole number of seconds");
    time_limit.set(@as(u64, limit) * 1000);
    var buffer: [24]u8 = undefined;
    const beyond = if (limit == 0) 0 else time_limit.patience(@as(u64, limit) * 1000) / 1000 + 30;
    pushTranslatedArg(count, &timeout_arg, "-timeout=", std.fmt.bufPrint(&buffer, "{d}", .{beyond}) catch unreachable);
}

/// The limit in MiB that libFuzzer has when none is given.
const default_memory_limit = "2048";

/// Hold each input to `megabytes`, and turn off libFuzzer's own limit.
fn pushMemoryLimit(count: *usize, megabytes: []const u8) void {
    setMemoryLimit(megabytes);
    pushArg(count, mutableLiteral("-rss_limit_mb=0"));
}

fn setMemoryLimit(megabytes: []const u8) void {
    memory_limit.set(std.fmt.parseUnsigned(u32, megabytes, 10) catch selectionError("--memory-limit needs a whole number of MiB"));
}

fn pushCommonFuzzArgs(count: *usize, directory: []const u8) void {
    std.Io.Threaded.global_single_threaded.allocator = std.heap.c_allocator;
    std.Io.Dir.createDirPath(.cwd(), std.Io.Threaded.global_single_threaded.io(), directory) catch {
        writeErr("could not create artifact directory\n");
        std.c._exit(2);
    };
    const separator = if (std.mem.endsWith(u8, directory, "/")) "" else "/";
    const artifact_prefix = std.mem.printSentinel(&artifact_prefix_arg, "-artifact_prefix={s}{s}", .{ directory, separator }, 0) catch {
        writeErr("artifact directory path is too long\n");
        std.c._exit(2);
    };
    pushArg(count, artifact_prefix.ptr);
    pushArg(count, mutableLiteral("-create_missing_dirs=1"));
}

fn translateFriendlyArgs(argc: *c_int, argv_ptr: *[*][*:0]u8) void {
    const original_count: usize = @intCast(argc.*);
    const original = argv_ptr.*;
    if (original_count < 2) {
        printHelp();
        std.c._exit(0);
    }

    const command = std.mem.span(original[1]);
    if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h") or std.mem.eql(u8, command, "help")) {
        printHelp();
        std.c._exit(0);
    }

    var count: usize = 0;
    pushArg(&count, original[0]);

    if (std.mem.eql(u8, command, "explore")) {
        pushMemoryLimit(&count, default_memory_limit);
        var next: usize = 2;
        var has_bound = false;
        var has_max_len = false;
        var using_default_corpus = false;
        if (next < original_count and !std.mem.startsWith(u8, std.mem.span(original[next]), "-")) {
            pushArg(&count, original[next]);
            next += 1;
        } else {
            pushArg(&count, mutableLiteral(".roc-star/corpus"));
            using_default_corpus = true;
        }
        while (next < original_count) : (next += 1) {
            const arg = std.mem.span(original[next]);
            if (std.mem.startsWith(u8, arg, "--runs=")) {
                has_bound = true;
                pushTranslatedArg(&count, &runs_arg, "-runs=", arg[7..]);
            } else if (std.mem.startsWith(u8, arg, "--time=")) {
                has_bound = true;
                pushTranslatedArg(&count, &time_arg, "-max_total_time=", arg[7..]);
            } else if (std.mem.startsWith(u8, arg, "--max-input-size=")) {
                has_max_len = true;
                pushTranslatedArg(&count, &max_input_size_arg, "-max_len=", arg[17..]);
            } else if (std.mem.startsWith(u8, arg, "--memory-limit=")) {
                setMemoryLimit(arg[15..]);
            } else if (std.mem.startsWith(u8, arg, "--timeout=")) {
                pushTimeLimit(&count, arg[10..]);
            } else if (std.mem.startsWith(u8, arg, "--dictionary=")) {
                pushTranslatedArg(&count, &dictionary_arg, "-dict=", arg[13..]);
            } else if (std.mem.startsWith(u8, arg, "--seed=")) {
                pushTranslatedArg(&count, &seed_arg, "-seed=", arg[7..]);
            } else if (std.mem.eql(u8, arg, "--no-detect-leaks")) {
                leak_detection_enabled = false;
            } else if (std.mem.startsWith(u8, arg, "--goal-dir=")) {
                quality.setGoalDirectory(arg[11..]);
            } else if (std.mem.startsWith(u8, arg, "--artifact-dir=")) {
                artifact_directory = arg[15..];
                if (artifact_directory.len == 0) {
                    writeErr("--artifact-dir must not be empty\n");
                    std.c._exit(2);
                }
            } else if (std.mem.eql(u8, arg, "--print-final-stats")) {
                pushArg(&count, mutableLiteral("-print_final_stats=1"));
            } else if (std.mem.eql(u8, arg, "--help")) {
                printHelp();
                std.c._exit(0);
            } else {
                writeErr("unknown run option: ");
                writeErr(arg);
                writeErr("\nUse TARGET --help for friendly options or TARGET raw for native libFuzzer flags.\n");
                std.c._exit(2);
            }
        }
        if (using_default_corpus) {
            std.Io.Dir.cwd().createDirPath(profile_command.io(), ".roc-star/corpus") catch selectionError("cannot create corpus directory");
        }
        pushCommonFuzzArgs(&count, artifact_directory);
        if (!has_bound) pushArg(&count, mutableLiteral("-max_total_time=60"));
        // A worst-case search with a size bound looks for the worst input of
        // that size from the start, rather than letting libFuzzer grow the
        // length slowly (which it delays while new inputs keep being kept).
        if (has_max_len and perf.maximizing()) pushArg(&count, mutableLiteral("-len_control=0"));
        friendly_run_active = true;
        setTranslatedArgs(argc, argv_ptr, count);
        return;
    }

    // Every process the engine starts from here on is one of its own. It gets
    // the engine's limit as it was changed here, and the host's in this name.
    const is_worker = getenv(engine_worker_variable) != null;
    const inherited = if (is_worker) getenv(engine_limit_variable) else null;
    const inherited_memory = if (is_worker) getenv(engine_memory_variable) else null;
    if (setenv(engine_worker_variable, "1", 1) != 0) selectionError("cannot pass the native mode to workers");
    if (std.mem.eql(u8, command, "raw")) {
        var memory: [*:0]const u8 = inherited_memory orelse default_memory_limit;
        var index: usize = 2;
        while (index < original_count) : (index += 1) {
            const arg = std.mem.span(original[index]);
            if (std.mem.startsWith(u8, arg, quality.minimize.argument)) {
                quality.minimize.assign(arg[quality.minimize.argument.len..]) catch selectionError("cannot open the shared state of a search");
            } else if (std.mem.startsWith(u8, arg, "-rss_limit_mb=")) {
                if (inherited_memory == null) memory = original[index] + 14;
            } else if (inherited == null and std.mem.startsWith(u8, arg, "-timeout=")) {
                pushTimeLimit(&count, arg[9..]);
                if (setenv(engine_limit_variable, original[index] + 9, 1) != 0) selectionError("cannot pass the time limit to workers");
            } else pushArg(&count, original[index]);
        }
        pushMemoryLimit(&count, std.mem.span(memory));
        if (setenv(engine_memory_variable, memory, 1) != 0) selectionError("cannot pass the memory limit to workers");
        if (inherited) |seconds| time_limit.set((std.fmt.parseUnsigned(u64, std.mem.span(seconds), 10) catch 0) * 1000);
        setTranslatedArgs(argc, argv_ptr, count);
        return;
    }

    // Options given before the command are gone by now.
    refuseUnknownCommand(argc.*, original);
    // A single leading dash is native libFuzzer too, without the word `raw`.
}

const engine_worker_variable = "ROC_STAR_ENGINE_WORKER";
const engine_limit_variable = "ROC_STAR_ENGINE_TIMEOUT";
const engine_memory_variable = "ROC_STAR_ENGINE_MEMORY";

/// libFuzzer starts its workers with the arguments it was given, in which
/// `raw` is no longer there and a corpus directory may come first. Put `raw`
/// back, so that nothing reads the directory as a command.
fn recogniseEngineWorker(argc: *c_int, argv: *[*][*:0]u8) void {
    if (getenv(engine_worker_variable) == null) return;
    const count: usize = @intCast(argc.*);
    if (count < 2) return;
    const first = std.mem.span(argv.*[1]);
    if (std.mem.eql(u8, first, "raw") or std.mem.startsWith(u8, first, "__")) return;
    const extended = std.heap.c_allocator.allocSentinel(?[*:0]u8, count + 1, null) catch selectionError("out of memory");
    extended[0] = argv.*[0];
    extended[1] = mutableLiteral("raw");
    for (1..count) |i| extended[i + 1] = argv.*[i];
    argv.* = @ptrCast(extended.ptr);
    argc.* += 1;
}

fn selectionError(message: []const u8) noreturn {
    writeErr(message);
    writeErr("\nUse --list-targets to list available properties.\n");
    std.c._exit(2);
}

fn listTargets(count: u64) void {
    for (0..@intCast(count)) |index| {
        const name = abi.roc_star_name(heldTarget(), @intCast(index));
        writeOut(name.asSlice());
        // Only workloads carry a kind, so the names of other targets read
        // as before.
        switch (suiteKind(@intCast(index))) {
            .bench_workload => writeOut("\tbench workload"),
            .bench_scenario => writeOut("\tbench scenario"),
            .model_explore => writeOut("\tmodel explore"),
            .model_mutants => writeOut("\tmodel mutants"),
            .fuzz_mutants => writeOut("\tfuzz mutants"),
            .solve => writeOut("\tsolve"),
            else => {},
        }
        writeOut("\n");
        name.decref(&roc_host);
    }
}

fn asksForHelp(argc: c_int, argv: [*][*:0]u8) bool {
    if (argc != 2) return false;
    for ([_][]const u8{ "--help", "-h", "help" }) |word| if (std.mem.eql(u8, std.mem.span(argv[1]), word)) return true;
    return false;
}

/// A word in the place of the command that is no command is a mistake, never
/// a run that found nothing.
fn refuseUnknownCommand(argc: c_int, argv: [*][*:0]u8) void {
    if (argc < 2) return;
    const command = std.mem.span(argv[1]);
    if (std.mem.startsWith(u8, command, "-") or std.mem.startsWith(u8, command, "__")) return;
    for (commands.target_commands) |one| if (std.mem.eql(u8, command, one)) return;
    writeErr("roc-star: unknown command ");
    writeErr(command);
    writeErr("; TARGET --help lists the commands\n");
    std.c._exit(2);
}

// Selection happens before the quality supervisor or libFuzzer sees argv.
// The inherited name keeps the same property selected across supervisor,
// replay, minimization and raw libFuzzer exec workers.
fn selectTarget(argc: *c_int, argv: *[*][*:0]u8) void {
    const count = abi.roc_star_target_count(heldTarget());
    if (count == 0 or count > 4096) selectionError("invalid fuzz target inventory");
    var requested: ?[]const u8 = null;
    var list = false;
    var input: usize = 1;
    var output: usize = 1;
    const original_count: usize = @intCast(argc.*);
    while (input < original_count) : (input += 1) {
        const argument = std.mem.span(argv.*[input]);
        if (std.mem.eql(u8, argument, "--list-targets")) {
            list = true;
        } else if (std.mem.eql(u8, argument, "--target") or std.mem.startsWith(u8, argument, "--target=")) {
            if (requested != null) selectionError("select exactly one --target");
            if (std.mem.eql(u8, argument, "--target")) {
                input += 1;
                if (input >= original_count) selectionError("--target needs a name");
                requested = std.mem.span(argv.*[input]);
            } else requested = argument[9..];
            if (requested.?.len == 0) selectionError("--target needs a name");
        } else {
            argv.*[output] = argv.*[input];
            output += 1;
        }
    }
    argc.* = @intCast(output);
    if (list) {
        listTargets(count);
        std.c._exit(0);
    }
    refuseUnknownCommand(argc.*, argv.*);
    if (requested == null) {
        if (getenv("ROC_STAR_SELECTED_TARGET")) |inherited| requested = std.mem.span(inherited);
    }
    // A suite of one property and some Bench workloads selects the property:
    // the workloads are measured with `bench`, never checked.
    if (requested == null and count > 1) {
        var only: ?u64 = null;
        var properties: usize = 0;
        var benches: u64 = 0;
        for (0..@intCast(count)) |index| {
            if (benchKind(@intCast(index)) != null) benches += 1;
            if (suiteKind(@intCast(index)) != .fuzz) continue;
            properties += 1;
            only = @intCast(index);
        }
        const campaign = isCampaign(argc.*, argv.*) and !asksForHelp(argc.*, argv.*);
        if (campaign and (properties == 1 or benches == count)) for (0..@intCast(count)) |index| {
            const kind = benchKind(@intCast(index)) orelse continue;
            const name = abi.roc_star_name(heldTarget(), @intCast(index));
            defer name.decref(&roc_host);
            addWorkload(name.asSlice(), kind);
        };
        if (campaign and benches == count) {
            requested = workloads.items[0].target;
        } else if (properties == 0 and !asksForHelp(argc.*, argv.*)) {
            var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            writeErr("roc-star: nothing was checked: this suite has no property targets; run it with: ");
            writeErr(commands.line(arena.allocator(), &.{ executable_name, "suite" }));
            writeErr("\n");
            std.c._exit(2);
        }
        if (properties == 1) {
            const name = abi.roc_star_name(heldTarget(), only.?);
            defer name.decref(&roc_host);
            requested = std.heap.c_allocator.dupe(u8, name.asSlice()) catch null;
        }
    }
    if (requested == null and count > 1) {
        if (asksForHelp(argc.*, argv.*)) {
            writeOut("Select a property with --target=NAME, then use its normal runner commands.\n");
            listTargets(count);
            std.c._exit(0);
        }
        selectionError("this executable has multiple properties; select --target=NAME");
    }
    selected_target = 0;
    if (requested) |wanted| {
        var found = false;
        for (0..@intCast(count)) |index| {
            const name = abi.roc_star_name(heldTarget(), @intCast(index));
            defer name.decref(&roc_host);
            if (std.mem.eql(u8, wanted, name.asSlice())) {
                if (found) selectionError("ambiguous fuzz target name");
                selected_target = @intCast(index);
                found = true;
            }
        }
        if (!found) selectionError("unknown fuzz target name");
    }
    const name = abi.roc_star_name(heldTarget(), selected_target);
    defer name.decref(&roc_host);
    if (name.asSlice().len > selected_name.len - 1) selectionError("fuzz target name is too long");
    @memcpy(selected_name[0..name.asSlice().len], name.asSlice());
    selected_name[name.asSlice().len] = 0;
    const argument = std.fmt.bufPrint(&target_argument, "--target={s}", .{name.asSlice()}) catch selectionError("fuzz target name is too long");
    target_argument[argument.len] = 0;
    quality.setTargetArgument(argument);
    quality.setSelectorNeeded(count > 1);
    quality.setRecordedInput(isTrace(selected_target));
    if (setenv("ROC_STAR_SELECTED_TARGET", @ptrCast(&selected_name), 1) != 0) selectionError("cannot pass target selection to workers");
    syncZigGlobalEnviron();
}

fn selectMutant(argc: *c_int, argv: *[*][*:0]u8) void {
    var requested: ?u64 = null;
    var input: usize = 1;
    var output: usize = 1;
    const original_count: usize = @intCast(argc.*);
    while (input < original_count) : (input += 1) {
        const argument = std.mem.span(argv.*[input]);
        if (std.mem.eql(u8, argument, "--mutant") or std.mem.startsWith(u8, argument, "--mutant=")) {
            if (requested != null) selectionError("select at most one --mutant slot");
            const raw = if (std.mem.eql(u8, argument, "--mutant")) blk: {
                input += 1;
                if (input >= original_count) selectionError("--mutant needs a slot index");
                break :blk std.mem.span(argv.*[input]);
            } else argument[9..];
            if (raw.len == 0) selectionError("--mutant needs a slot index");
            requested = std.fmt.parseUnsigned(u64, raw, 10) catch selectionError("--mutant slot must be an unsigned integer");
        } else {
            argv.*[output] = argv.*[input];
            output += 1;
        }
    }
    argc.* = @intCast(output);
    if (requested == null) {
        if (getenv("ROC_STAR_SELECTED_MUTANT")) |inherited| {
            const raw = std.mem.span(inherited);
            if (raw.len > 0) {
                requested = std.fmt.parseUnsigned(u64, raw, 10) catch selectionError("invalid inherited mutant slot");
            }
        }
    }
    const slot = requested orelse return;
    const kind = suiteKind(selected_target);
    if (kind != .model_mutants and kind != .fuzz_mutants) selectionError("--mutant applies only to mutant targets");
    const count = abi.roc_star_mutant_count(heldTarget(), selected_target);
    if (slot > count) selectionError("mutant slot is outside the declared inventory");
    var env_buf: [32]u8 = undefined;
    const env_val = std.fmt.bufPrintSentinel(&env_buf, "{d}", .{slot}, 0) catch selectionError("mutant slot is too large");
    if (setenv("ROC_STAR_SELECTED_MUTANT", env_val.ptr, 1) != 0) selectionError("cannot pass mutant selection to workers");
    syncZigGlobalEnviron();
    if (root_held_target == null) root_held_target = held_target;
    building_target = true;
    held_target = abi.roc_star_mutant_target(heldTarget(), selected_target, slot);
    building_target = false;
    selected_target = 0;
}

pub export fn LLVMFuzzerInitialize(argc: *c_int, argv: *[*][*:0]u8) callconv(.c) c_int {
    if (native.windows) native.star_utf8_argv(argc, argv);
    if (argc.* > 0) executable_name = std.mem.span(argv.*[0]);
    const serves_suite = argc.* > 1 and std.mem.eql(u8, std.mem.span(argv.*[1]), "__suite_live");
    time_limit.finish = &endAfterLimit;
    memory_limit.finish = &endAfterLimit;
    supervision.endWithSupervisor(if (serves_suite) &@import("perf/serve.zig").requestStop else null);
    recogniseEngineWorker(argc, argv);
    agent.configure(argc, argv);
    configurePolicy(argc, argv);
    crash_probe.configure(argc, argv);
    syncZigGlobalEnviron();
    quality.setDisplayExecutable(executable_name);
    dispatchSuite(argc, argv);
    takeRecordedInput(argc, argv);
    initHost();
    dispatchBench(argc, argv);
    selectTarget(argc, argv);
    selectMutant(argc, argv);
    dispatchCrashProbe(argc.*, argv.*);
    dispatchVerification(argc.*, argv.*);
    refuseBenchTargets(argc.*, argv.*);
    refuseTraceCampaign(argc.*, argv.*);
    crash_probe.validateCommand(argc.*, argv.*, suite_wire.active());
    perf.host = .{ .run_roc = &perfRunRoc, .make_input = &makeInput, .reset = &profileReset, .fail = &finishRocFailure, .target_name = &perfTargetName };
    perf.report_growth = &quality.healthGrowth;
    perf.configure(argc, argv);
    syncZigGlobalEnviron();
    // `TARGET run --help` and the like: the commands share one help.
    const raw_command = argc.* >= 2 and (std.mem.eql(u8, std.mem.span(argv.*[1]), "raw") or std.mem.startsWith(u8, std.mem.span(argv.*[1]), "__"));
    // With no argument at all the range would run backwards.
    if (!raw_command and argc.* > 2) for (2..@as(usize, @intCast(argc.*))) |i| {
        const arg = std.mem.span(argv.*[i]);
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printHelp();
            std.c._exit(0);
        }
    };
    const active_kind = suiteKind(selected_target);
    if (active_kind == .model_mutants or active_kind == .fuzz_mutants) {
        selectionError("use TARGET suite --target=NAME (or --mutant=SLOT) to run a mutant target");
    }
    dispatchProfile(argc, argv);
    if (perf.enabled or (argc.* >= 2 and std.mem.eql(u8, std.mem.span(argv.*[1]), "cost"))) {
        loadGoals();
        perf.costCommand(argc.*, argv.*);
        perf.prepareKeepCost(argc.*, argv.*);
        syncZigGlobalEnviron();
        // Agent output has no progress lines: the search reports into the log.
        if (!agent.enabled and (argc.* < 2 or std.mem.eql(u8, std.mem.span(argv.*[1]), "explore") or std.mem.eql(u8, std.mem.span(argv.*[1]), "run"))) perf.shareProgress();
    }
    quality.setPerformanceArguments(perf.forwardedArguments());
    quality.setRequireBudgetExceeded(perf.hadKeepCost());
    dispatchQuality(argc, argv);
    translateFriendlyArgs(argc, argv);
    // Only a process that libFuzzer will drive reaches this point.
    crash_stack.reserve();
    loadGoals();
    quality.healthGoalInventory(goal_tracker.count);
    coverage.register();
    registerGoalCoverage();
    if (friendly_run_active and argc.* >= 2) perf.startSearch(std.mem.span(argv.*[1]));
    return 0;
}

pub export fn LLVMFuzzerTestOneInput(data: ?[*]const u8, size: usize) callconv(.c) c_int {
    // Before anything calls into Roc, which sets counters.
    if (coverage.probe.observe()) |read| quality.healthCoverage(coverage.built(), read);
    initHost();
    const input: []const u8 = if (size == 0) &.{} else data.?[0..size];
    if (quality.minimize.work(input, &judgeCandidate)) return 0;
    return testInput(input);
}

fn judgeCandidate(input: []const u8) void {
    _ = testInput(input);
}

fn testInput(input: []const u8) c_int {
    current_input_ptr = input.ptr;
    current_input_len = input.len;
    // A completed iteration must free everything it allocated, including the
    // input list built below. Sampling the balance here rather than inside the
    // target keeps this honest for every target, pure ones included, without
    // any target having to opt in.
    quality.healthAttempt(input);
    engine.reset(engine.live_allocs, engine.live_bytes);
    goal_tracker.begin();
    quality.healthObservationReady();
    const live_before = physical_live_allocs;
    const bytes_before = physical_live_bytes;
    const measured = runInput(input);
    const status = measured.status;
    if (leak_detection_enabled and (physical_live_allocs > live_before or physical_live_bytes > bytes_before)) {
        reportLeak(physical_live_allocs -| live_before, physical_live_bytes -| bytes_before);
    }
    quality.healthFinishStatus(status);
    if (!engine.complete() or (status == 0 and engine.region_count == 0)) {
        writeErr("[roc-star observation failure] invalid metrics or unfinished region\n");
        finishRocFailure();
    }
    if (!engine.trace_rules_passed) {
        writeErr("[roc-star trace violation] trace rule failed\n");
        finishRocFailure();
    }
    // A budget is judged, and a cost high-water mark recorded, only for a
    // kept input, as a goal is reached only by one.
    if (status == 0 and perf.enabled) {
        perf.enforce(input, measured.costs);
        perf.observe(input, measured.costs);
    }
    // Only a kept input reaches a goal. Its counters stay set until the next
    // input, which is when libFuzzer reads them.
    if (status == 0) {
        quality.healthGoalsReached(goal_tracker.reached(), input);
        quality.healthObserveRegions(engine);
    } else goal_tracker.begin();
    current_input_ptr = null;
    current_input_len = 0;
    return if (status == 0) 0 else -1;
}

/// An input can leave as many allocations as before, and larger ones.
fn leakMessage(buffer: *[160]u8, allocations: u64, bytes: u64) []const u8 {
    return (if (allocations == 0)
        std.fmt.bufPrint(buffer, "[roc-star leak] {d} more byte(s) stayed allocated after this input, in as many allocations as before it\n", .{bytes})
    else if (bytes == 0)
        std.fmt.bufPrint(buffer, "[roc-star leak] {d} allocation(s) from this input were never freed\n", .{allocations})
    else
        std.fmt.bufPrint(buffer, "[roc-star leak] {d} allocation(s) with {d} byte(s) from this input were never freed\n", .{ allocations, bytes })) catch unreachable;
}

fn reportLeak(allocations: u64, bytes: u64) void {
    var buffer: [160]u8 = undefined;
    writeErr(leakMessage(&buffer, allocations, bytes));
    finishRocFailure();
}

// libFuzzer normally receives these hooks from a sanitizer runtime. Roc fuzz
// mode is coverage-only, so the standalone executable supplies the small
// coordination subset the driver needs for clean crash reporting.
pub export fn __sanitizer_acquire_crash_state() callconv(.c) c_int {
    return if (@cmpxchgStrong(u8, &sanitizer_crash_state, 0, 1, .seq_cst, .seq_cst) == null) 1 else 0;
}

pub export fn __sanitizer_print_stack_trace() callconv(.c) void {}

pub export fn __sanitizer_set_death_callback(callback: ?*const fn () callconv(.c) void) callconv(.c) void {
    sanitizer_death_callback = callback;
}
