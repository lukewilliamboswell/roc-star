//! `TARGET bench [WORKLOAD...] [--time=SECONDS] [--output=DIR] [--serve [--port=N] [--no-open]]`
//!
//! Runs the executable's `Bench` workloads in this process, without
//! libFuzzer or the quality supervisor. A workload is a target whose `kind`
//! is `Workload` (cases) or `Scenario` (one fixed case); its `plan` lists its
//! cases, each a Roc value in the platform's binary encoding (see
//! bench_cases.zig and platform/Bench.roc), its `max_growth` ceiling and
//! what its growth is fitted against. Each run of a case calls the target
//! once with the case: Roc builds the input (`setup`, not measured), hands
//! it through the host (`Bench.input!`), and runs the body between the
//! hosted `Bench.start!` and `Bench.stop!`, which call `start` and `stop`
//! here, so only that region is timed, counted, sampled and
//! allocation-profiled. The empty region's own cost, the floor, is
//! calibrated once (`calibrateFloor`) and subtracted from instructions and
//! cycles.
//!
//! Per case, three passes, as `profile` does, so they do not perturb each
//! other:
//!
//! 1. metrics: warm up, then repeat until there are `min_runs` runs and
//!    `min_time` has passed, or `--time` (or `max_runs`) is reached, timing
//!    every run individually (ns, instructions, cycles, allocs, alloc_bytes,
//!    peak_live_bytes, realloc_moved_bytes);
//! 2. cpu: repeat with SIGPROF sampling open only inside the region, until
//!    `cpu_samples` samples or `cpu_time` (each case gets its own share);
//! 3. allocations: one run with exact allocation stacks.
//!
//! Then, per workload with cases, a growth fit of each metric's median
//! against the fit axis (a varying case parameter, or the sizes `measure`
//! reports), and of each Roc function's inclusive cost (sample share x
//! median instructions), and a fit of the headline cost against every other
//! axis. Cases that differ only in their `seed` are instances of one case:
//! measured one by one, then fitted on the median of their medians with
//! their spread as the noise. A declared `max_growth` is judged against
//! these fits. Terminal summary first, then `bench.json`
//! ("roc-star-bench/0"), and folded stacks per case.

const std = @import("std");
const native = @import("../native.zig");
const builtin = @import("builtin");
const abi = @import("../roc_platform_abi.zig");
const quality = @import("../quality_runner.zig");
const capture = @import("capture.zig");
const sampler = @import("sampler.zig");
const alloc_profile = @import("alloc_profile.zig");
const counters = @import("counters.zig");
const model = @import("model.zig");
const suite_wire = @import("../suite_wire.zig");
const verdicts = @import("../verdict.zig");
const exit_cause = @import("../exit_cause.zig");
const reasons_of = @import("../suite_reasons.zig");
const profile_command = @import("profile_command.zig");
const stats = @import("bench_stats.zig");
const growth_limit = @import("growth_limit.zig");
const symbols = @import("symbols.zig");
const agent = @import("agent.zig");
const commands = @import("../commands.zig");
const unwind = @import("unwind.zig");
const bench_serve = @import("bench_serve.zig");
const serve = @import("serve.zig");
const cases_mod = @import("bench_cases.zig");

const nowNs = profile_command.nowNs;
const io = profile_command.io;

pub const schema = "roc-star-bench/0";

pub const Kind = enum { workload, scenario };

/// What a workload's growth is fitted against (platform/Target.roc `Plan`).
pub const MeasureKind = enum { case, input, output };

pub const Ceiling = growth_limit.Ceiling;
const Shape = growth_limit.Shape;

/// A workload's plan, copied out of Roc.
pub const Plan = struct {
    /// Each case in the platform's binary encoding.
    cases: []const []const u8,
    max_growth: ?Ceiling,
    measure: MeasureKind,
};

pub const Host = struct {
    target_count: *const fn () u64,
    /// The member's name, copied into the allocator.
    name: *const fn (std.mem.Allocator, u64) []const u8,
    /// The member's bench kind; null for a property.
    kind: *const fn (u64) ?Kind,
    /// The member's plan, copied into the allocator.
    plan: *const fn (std.mem.Allocator, u64) Plan,
    /// One run of an empty workload through the measured region.
    floor_run: *const fn () void,
    held_target: *const fn () *abi.Target,
    /// From now on, a case for which Roc holds more bytes than this fails at
    /// the allocation that does it.
    hold: *const fn (bytes: u64) void,
    reset: *const fn () void,
    make_input: *const fn (bytes: []const u8) abi.RocListWith(u8, false),
};

// ---------------------------------------------------------------------------
// The measured region, driven by the hosted Bench.start! and Bench.stop!.

/// Set while the bench command runs; the hooks look at nothing else.
pub var armed: bool = false;
/// Inside the measured region.
pub var measuring: bool = false;
/// Set for a run whose `measure` sizes are wanted (Bench.wants_size!).
pub var wants_size: bool = false;

const Pass = enum { metrics, cpu, allocs };
var pass: Pass = .metrics;
/// Regions started and stopped so far; one run starts and stops one.
var starts: u64 = 0;
var stops: u64 = 0;
/// The sizes the last run that was asked for them reported, encoded.
var reported_size: ?[]const u8 = null;

/// The cost of an empty region: what `start`, `stop` and the call into an
/// identity `run` cost by themselves. Subtracted from every run's
/// instructions and cycles once calibrated.
const Floor = struct {
    instructions: u64 = 0,
    cycles: u64 = 0,
    ns: f64 = 0,
    cpu_ns: f64 = 0,
    /// The runs' spread (MAD) of instructions.
    instructions_mad: f64 = 0,
    runs: u64 = 0,
};
var floor: Floor = .{};

const Run = struct {
    ns: u64 = 0,
    instructions: u64 = 0,
    cycles: u64 = 0,
    allocs: u64 = 0,
    alloc_bytes: u64 = 0,
    peak_live_bytes: u64 = 0,
    realloc_moved_bytes: u64 = 0,
    /// CPU time of the measured thread.
    cpu_ns: u64 = 0,
};

var current: Run = .{};
var live: i64 = 0;
var peak: i64 = 0;
var hw0: counters.Reading = .{};
var t0: u64 = 0;
var thread0: u64 = 0;
var thread_unit_ns: f64 = 1;

/// Bench.start!: the run's input is ready. Reads the clocks last.
pub fn regionStart() void {
    if (!armed) return;
    if (measuring) fail("Bench.start! ran inside a measured region: a run measures one region", .{});
    starts += 1;
    current = .{};
    live = 0;
    peak = 0;
    measuring = true;
    if (pass == .allocs) {
        alloc_profile.beginInput();
        alloc_profile.active = true;
    }
    if (pass == .metrics) hw0 = counters.read();
    if (pass == .metrics) thread0 = native.threadTime();
    // The clock is read outside the sampled window, so its reads are never
    // samples of the run.
    t0 = nowNs();
    sampler.enter();
}

/// Bench.stop!: `run` has returned. Reads the clocks first.
pub fn regionStop() void {
    if (!measuring) return;
    sampler.leave();
    const t1 = nowNs();
    const thread1 = if (pass == .metrics) native.threadTime() else thread0;
    var hw: counters.Reading = .{};
    if (pass == .metrics) hw = counters.delta(hw0, counters.read());
    alloc_profile.active = false;
    measuring = false;
    stops += 1;
    current.ns = t1 - t0;
    current.instructions = hw.instructions -| floor.instructions;
    current.cycles = hw.cycles -| floor.cycles;
    current.cpu_ns = @intFromFloat(@round(@max(0, @as(f64, @floatFromInt(thread1 -| thread0)) * thread_unit_ns - floor.cpu_ns)));
    current.peak_live_bytes = @intCast(@max(peak, 0));
}

/// Bench.done!: the input and result are handed over after the region.
pub fn regionDone() void {
    if (measuring) fail("Bench.done! ran inside a measured region", .{});
}

/// Bench.size!: the sizes `measure` read in this run, encoded.
pub fn reportSize(bytes: []const u8) void {
    if (!wants_size) return;
    wants_size = false;
    reported_size = std.heap.c_allocator.dupe(u8, bytes) catch null;
}

pub fn onAlloc(len: usize) void {
    current.allocs += 1;
    current.alloc_bytes += len;
    live += @intCast(len);
    peak = @max(peak, live);
}

pub fn onRealloc(old_len: usize, new_len: usize) void {
    current.allocs += 1;
    current.alloc_bytes += new_len;
    current.realloc_moved_bytes += @min(old_len, new_len);
    // Both blocks exist while the bytes are copied.
    live += @intCast(new_len);
    peak = @max(peak, live);
    live -= @intCast(old_len);
}

pub fn onDealloc(len: usize) void {
    live -= @intCast(len);
}

// ---------------------------------------------------------------------------
// Options

pub const Options = struct {
    drift_sentinel: bool = false,
    /// Seconds that all profiles together may take, for the suite.
    profile_time_s: f64 = std.math.inf(f64),
    names: std.ArrayList([]const u8) = .empty,
    /// Cap on the metrics pass of one case.
    max_time_s: f64 = 3.0,
    min_time_s: f64 = 0.5,
    min_runs: u64 = 10,
    max_runs: u64 = 100_000,
    /// The CPU pass of one case stops at this many samples in the region or
    /// after `cpu_time_s`.
    cpu_samples: u64 = 2000,
    cpu_time_s: f64 = 1.0,
    interval_us: u32 = 100,
    cpu: bool = true,
    allocs: bool = true,
    output: []const u8 = ".roc-star/bench",
    serve: bool = false,
    port: ?u16 = null,
    open_browser: bool = true,
    unwind: profile_command.UnwindChoice = .auto,
    source_dirs: std.ArrayList([]const u8) = .empty,
    /// Run every case in this process (a crash then ends the bench).
    in_process: bool = false,
    /// Seconds a case may take before it is killed and reported.
    timeout_s: ?f64 = null,
    /// Megabytes a case's process may hold.
    memory_limit_mb: ?u64 = null,
    /// Sizes that replace a workload's declared ones.
    sizes: ?[]const u64 = null,
    /// Sizes for one workload, or values for one case parameter, by name
    /// (`--sizes=NAME=A,B,C`).
    named_sizes: std.ArrayList(Named) = .empty,
    /// Leave out declared sizes above this.
    max_size: ?u64 = null,
    /// Multiply the declared sizes by this.
    scale: ?f64 = null,
    /// Keep only the cases whose parameter has one of these values
    /// (`--where=PARAM=V,W`).
    where: std.ArrayList(Where) = .empty,
    /// What else makes `bench` exit with status 1 (`--fail-on=`).
    fail_on: FailOn = .{},
    /// `--list`: list the workloads and their cases, measure nothing.
    list: bool = false,

    /// Whether the command line chooses the cases, by other sizes or a filter.
    fn replacesSizes(o: *const Options) bool {
        return o.sizes != null or o.named_sizes.items.len > 0 or o.scale != null or o.max_size != null or o.where.items.len > 0;
    }
};

const Named = struct { name: []const u8, sizes: []const u64 };
const Where = struct { param: []const u8, values: []const []const u8 };

/// A failed case always fails the bench.
const FailOn = struct {
    /// A cost over its workload's declared `max_growth` (the default).
    max_growth: bool = true,
    /// Any super-linear growth finding, declared ceiling or not.
    super_linear: bool = false,
};

const fail = struct {
    fn f(comptime fmt: []const u8, args: anytype) noreturn {
        var buffer: [4096]u8 = undefined;
        writeFd(2, "roc-star bench: ");
        writeFd(2, std.fmt.bufPrint(&buffer, fmt, args) catch "error");
        writeFd(2, "\n");
        std.c._exit(2);
    }
}.f;

fn writeFd(fd: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = native.write(fd, left.ptr, left.len);
        if (n <= 0) return;
        left = left[@intCast(n)..];
    }
}

fn parseSeconds(arg: []const u8, prefix: []const u8) f64 {
    const v = std.fmt.parseFloat(f64, arg[prefix.len..]) catch fail("invalid {s}{s}", .{ prefix, arg[prefix.len..] });
    if (!(v > 0)) fail("{s} must be positive", .{prefix[0 .. prefix.len - 1]});
    return v;
}

fn parse(allocator: std.mem.Allocator, argc: usize, argv: [*][*:0]u8) !Options {
    var o: Options = .{};
    var time_given = false;
    var index: usize = 2;
    while (index < argc) : (index += 1) {
        const arg = std.mem.span(argv[index]);
        if (std.mem.startsWith(u8, arg, "--time=")) {
            o.max_time_s = parseSeconds(arg, "--time=");
            time_given = true;
        } else if (std.mem.startsWith(u8, arg, "--min-time=")) {
            // 0 is allowed: stop as soon as there are --min-runs runs.
            o.min_time_s = std.fmt.parseFloat(f64, arg[11..]) catch fail("invalid --min-time={s}", .{arg[11..]});
            if (!(o.min_time_s >= 0)) fail("--min-time must not be negative", .{});
        } else if (std.mem.startsWith(u8, arg, "--min-runs=")) {
            o.min_runs = std.fmt.parseInt(u64, arg[11..], 10) catch fail("invalid --min-runs: {s}", .{arg[11..]});
            if (o.min_runs == 0) fail("--min-runs must be positive", .{});
        } else if (std.mem.startsWith(u8, arg, "--max-runs=")) {
            o.max_runs = std.fmt.parseInt(u64, arg[11..], 10) catch fail("invalid --max-runs: {s}", .{arg[11..]});
            if (o.max_runs == 0) fail("--max-runs must be positive", .{});
        } else if (std.mem.startsWith(u8, arg, "--cpu-time=")) {
            o.cpu_time_s = parseSeconds(arg, "--cpu-time=");
        } else if (std.mem.startsWith(u8, arg, "--cpu-samples=")) {
            o.cpu_samples = std.fmt.parseInt(u64, arg[14..], 10) catch fail("invalid --cpu-samples: {s}", .{arg[14..]});
        } else if (std.mem.startsWith(u8, arg, "--interval-us=")) {
            o.interval_us = std.fmt.parseInt(u32, arg[14..], 10) catch fail("invalid --interval-us: {s}", .{arg[14..]});
            if (o.interval_us == 0) fail("--interval-us must be positive", .{});
        } else if (std.mem.eql(u8, arg, "--no-cpu")) {
            o.cpu = false;
        } else if (std.mem.eql(u8, arg, "--no-allocs")) {
            o.allocs = false;
        } else if (std.mem.startsWith(u8, arg, "--output=")) {
            o.output = arg[9..];
            if (o.output.len == 0) fail("--output must not be empty", .{});
        } else if (std.mem.startsWith(u8, arg, "--source-dir=")) {
            try o.source_dirs.append(allocator, arg[13..]);
        } else if (std.mem.startsWith(u8, arg, "--unwind=")) {
            o.unwind = std.meta.stringToEnum(profile_command.UnwindChoice, arg[9..]) orelse fail("invalid --unwind: {s} (auto, frame-pointers or tables)", .{arg[9..]});
        } else if (std.mem.startsWith(u8, arg, "--where=")) {
            const value = arg[8..];
            const eq = std.mem.indexOfScalar(u8, value, '=') orelse fail("--where needs PARAM=VALUE[,VALUE...]: {s}", .{value});
            var values: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, value[eq + 1 ..], ',');
            while (it.next()) |part| try values.append(allocator, std.mem.trim(u8, part, " "));
            if (eq == 0 or values.items.len == 0) fail("--where needs PARAM=VALUE[,VALUE...]: {s}", .{value});
            try o.where.append(allocator, .{ .param = value[0..eq], .values = values.items });
        } else if (std.mem.startsWith(u8, arg, "--fail-on=")) {
            o.fail_on = .{ .max_growth = false, .super_linear = false };
            var it = std.mem.splitScalar(u8, arg[10..], ',');
            while (it.next()) |part| {
                if (std.mem.eql(u8, part, "max-growth")) {
                    o.fail_on.max_growth = true;
                } else if (std.mem.eql(u8, part, "super-linear")) {
                    o.fail_on.max_growth = true;
                    o.fail_on.super_linear = true;
                } else if (!std.mem.eql(u8, part, "none")) fail("invalid --fail-on: {s} (max-growth, super-linear or none)", .{part});
            }
        } else if (std.mem.eql(u8, arg, "--list")) {
            o.list = true;
        } else if (std.mem.startsWith(u8, arg, "--sizes=")) {
            // --sizes=A,B,C for every workload, --sizes=NAME=A,B,C for one
            // workload or one case parameter.
            var value = arg[8..];
            var target: ?[]const u8 = null;
            if (std.mem.lastIndexOfScalar(u8, value, '=')) |eq| {
                target = value[0..eq];
                value = value[eq + 1 ..];
            }
            var list: std.ArrayList(u64) = .empty;
            var it = std.mem.splitScalar(u8, value, ',');
            while (it.next()) |part| {
                const v = std.fmt.parseInt(u64, std.mem.trim(u8, part, " "), 10) catch fail("invalid size in --sizes: {s}", .{part});
                try list.append(allocator, v);
            }
            if (list.items.len == 0) fail("--sizes needs at least one size", .{});
            if (target) |name| {
                try o.named_sizes.append(allocator, .{ .name = name, .sizes = list.items });
            } else {
                if (o.sizes != null) fail("--sizes is given twice; give it once, or as --sizes=NAME=A,B,C per workload", .{});
                o.sizes = list.items;
            }
        } else if (std.mem.startsWith(u8, arg, "--max-size=")) {
            o.max_size = std.fmt.parseInt(u64, arg[11..], 10) catch fail("invalid --max-size: {s}", .{arg[11..]});
        } else if (std.mem.startsWith(u8, arg, "--scale=")) {
            o.scale = parseSeconds(arg, "--scale=");
            if (!std.math.isFinite(o.scale.?) or o.scale.? > 1e6) fail("--scale must be a finite factor no larger than 1000000", .{});
        } else if (suite_wire.active() and std.mem.eql(u8, arg, "--drift-sentinel")) {
            o.drift_sentinel = true;
        } else if (suite_wire.active() and std.mem.startsWith(u8, arg, "--profile-time=")) {
            o.profile_time_s = parseSeconds(arg, "--profile-time=");
        } else if (std.mem.eql(u8, arg, "--in-process")) {
            o.in_process = true;
        } else if (std.mem.startsWith(u8, arg, "--timeout=")) {
            o.timeout_s = parseSeconds(arg, "--timeout=");
        } else if (std.mem.startsWith(u8, arg, "--memory-limit=")) {
            o.memory_limit_mb = std.fmt.parseInt(u64, arg[15..], 10) catch fail("invalid --memory-limit: {s} (megabytes)", .{arg[15..]});
        } else if (std.mem.eql(u8, arg, "--serve")) {
            o.serve = true;
        } else if (std.mem.eql(u8, arg, "--no-open")) {
            o.open_browser = false;
        } else if (std.mem.startsWith(u8, arg, "--port=")) {
            o.port = std.fmt.parseInt(u16, arg[7..], 10) catch fail("invalid --port: {s}", .{arg[7..]});
        } else if (std.mem.startsWith(u8, arg, "--target=")) {
            try o.names.append(allocator, arg[9..]);
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printHelp();
            std.c._exit(0);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            fail("unknown bench option: {s}", .{arg});
        } else try o.names.append(allocator, arg);
    }
    // A short cap also shortens the minimum, so `--time=0.1` is quick.
    if (time_given) o.min_time_s = @min(o.min_time_s, o.max_time_s);
    return o;
}

fn printHelp() void {
    writeFd(1,
        \\TARGET bench [WORKLOAD...] [OPTION...]
        \\  Measure the executable's Bench workloads (all of them, or those named).
        \\  Build without --fuzz (roc build --debug) for undistorted numbers.
        \\
        \\  --time=SECONDS        cap on the timed runs of one case (default 3)
        \\  --min-time=SECONDS    keep timing a case at least this long (default 0.5)
        \\  --min-runs=N          and at least this many runs (default 10)
        \\  --max-runs=N          stop timing a case after N runs (default 100000)
        \\  --cpu-time=SECONDS    CPU sampling per case (default 1; stops early at --cpu-samples)
        \\  --cpu-samples=N       samples wanted per case (default 2000)
        \\  --interval-us=N       sampling interval (default 100)
        \\  --list                list the workloads and their cases; measure nothing
        \\  --sizes=A,B,C         run workloads at these sizes instead of the declared ones
        \\  --sizes=NAME=A,B,C    the same for the workload NAME, or for the case parameter NAME
        \\  --max-size=N          leave out declared sizes above N
        \\  --scale=F             multiply the declared sizes by F (rounded)
        \\  --where=PARAM=V,W     keep only the cases whose parameter PARAM is one of the values
        \\  --fail-on=LIST        also exit 1 for: max-growth (a cost over a declared max_growth; the
        \\                        default), super-linear (growth over its limit, or over Linear without one), none
        \\                        (report only); a failed case always exits 1
        \\  --in-process          run every case in this process (for a debugger; a crash ends the bench)
        \\  --timeout=SECONDS     kill and report a case that runs longer (default 10x the passes' limits, at least 300)
        \\  --memory-limit=MB     fail a case for which Roc holds more at once, input included, 0 for no limit (default half the machine's memory)
        \\  --no-cpu, --no-allocs skip the CPU sampling or allocation profile pass
        \\  --output=DIR          where bench.json and folded/ go (default .roc-star/bench)
        \\  --serve               then serve the interactive report on 127.0.0.1 and open it: re-run a workload,
        \\                        try other sizes, see what changed (--port=N, --no-open: print the URL; Ctrl-C stops)
        \\  --source-dir=DIR      also look for the app's .roc files here (default: 4 levels below . and the executable's directory)
        \\  --agent               print one compact Markdown report for a coding agent (also ROC_STAR_AGENT=1)
        \\
    );
}

// ---------------------------------------------------------------------------
// Running cases

const metric_names = [_][]const u8{ "ns", "instructions", "cycles", "allocs", "alloc_bytes", "peak_live_bytes", "realloc_moved_bytes" };
const metric_count = metric_names.len;

fn metricOf(r: Run, m: usize) u64 {
    return switch (m) {
        0 => r.ns,
        1 => r.instructions,
        2 => r.cycles,
        3 => r.allocs,
        4 => r.alloc_bytes,
        5 => r.peak_live_bytes,
        6 => r.realloc_moved_bytes,
        else => unreachable,
    };
}

const Case = struct {
    label: []const u8,
    /// The value along the workload's fit axis: the swept parameter, or
    /// the size `measure` reported. The analysis fits against it.
    size: ?u64,
    /// The encoded case the target runs.
    bytes: []const u8,
    /// The case's parameters, decoded from `bytes`.
    params: []const cases_mod.Param = &.{},
    /// The value of the swept parameter: what `--sizes` replaces.
    sweep: ?u64 = null,
    /// The name of the case its instances share: `label` without the seed.
    group: []const u8 = "",
    seed: ?u64 = null,
    /// The sizes `measure` reported, encoded, and decoded.
    size_bytes: []const u8 = &.{},
    sizes: []const cases_mod.Param = &.{},
    /// An aggregated case: its instances, each measured on its own.
    instances: []Case = &.{},
    /// Part of the slice of cases the growth is fitted over: false for a
    /// case of a grid that is off the slice along the fit axis.
    in_fit: bool = true,
    is_sentinel: bool = false,
    /// Its net instructions cannot be told from an empty run's.
    at_floor: bool = false,
    runs: u64 = 0,
    warmup_runs: u64 = 0,
    start_offset_ms: u64 = 0,
    minor_page_faults: ?u64 = null,
    major_page_faults: ?u64 = null,
    wall_ns: u64 = 0,
    values: [metric_count][]u64 = @splat(&.{}),
    /// The CPU time of every timed run, and the case's: the median of its
    /// rounds' medians, with its relative standard error.
    cpu_values: []u64 = &.{},
    cpu_ns: f64 = 0,
    cpu_error: f64 = 0,
    rounds: []const Round = &.{},
    summary: [metric_count]stats.Summary = @splat(.{}),
    suite_summary: [metric_count]?stats.SuiteSummary = @splat(null),
    cpu_runs: u64 = 0,
    cpu_wall_ns: u64 = 0,
    cpu_samples: u64 = 0,
    cpu_outside: u64 = 0,
    cpu_incomplete: u64 = 0,
    /// How complete the sampled stacks are.
    unwind: UnwindQuality = .{},
    /// The crash or error that ended this case, when it failed.
    failed: ?[]const u8 = null,
    /// It failed because it was stopped at the bench's own limit on time or
    /// memory.
    limited: bool = false,
    /// `failed` says that it was stopped by the clock or by Ctrl-C. That is no
    /// fault of the program: the case is not judged.
    unfinished: bool = false,
    /// Why a profile of it is missing though its runs are measured.
    profile_missing: []const u8 = "",
    /// The sampling interval of the CPU pass.
    interval_us: u64 = 0,
    /// Time inside the measured region over the timed runs; the rest of
    /// `wall_ns` is setup and the runner.
    measured_ns: u64 = 0,
    /// A pass stopped at its wall-clock cap before its measured-time limit.
    wall_capped: bool = false,
    cpu_wall_capped: bool = false,
    /// Raw stack id -> samples.
    cpu_raw: std.AutoArrayHashMapUnmanaged(u32, u64) = .empty,
    /// Raw stack id -> allocations, requested/moved/peak bytes, short-lived allocations.
    alloc_raw: std.AutoArrayHashMapUnmanaged(u32, [5]u64) = .empty,
    alloc_sites: []const AllocationSite = &.{},
    alloc_profile_allocs: u64 = 0,
    alloc_profile_bytes: u64 = 0,
    /// Allocations whose stack did not reach the host boundary.
    alloc_incomplete: u64 = 0,
    /// Model stack id -> weight, after symbolization.
    cpu: []const [2]u64 = &.{},
    allocs: []const [2]u64 = &.{},
    alloc_bytes: []const [2]u64 = &.{},
    cpu_total: u64 = 0,
};

/// Timed runs of one case in one process.
const Round = struct {
    /// When it began, from the start of the bench.
    start_ms: u64,
    runs: u64,
    /// The median CPU time of its runs.
    cpu_ns: f64,
};

/// How far the CPU samples of a case can be trusted for attribution.
pub const UnwindQuality = struct {
    /// Signals the handler took inside the measured region.
    signals: u64 = 0,
    /// Signals the ticker sent during the pass.
    ticks: u64 = 0,
    /// Samples whose stack reaches the Roc entry point.
    rooted: u64 = 0,
    /// Samples whose unwind stopped short of the host boundary.
    incomplete: u64 = 0,
    /// Samples lost with the buffer full.
    dropped: u64 = 0,
    /// Samples deeper than the frames kept per sample (middle left out).
    elided: u64 = 0,
    max_depth: u64 = 0,
    max_stack_bytes: u64 = 0,
    handler_ns: u64 = 0,
    rule_misses: u64 = 0,
    read_failures: u64 = 0,
    /// Frames stepped by assuming a frame record.
    guessed: u64 = 0,
    /// Samples whose walk stopped at `unwind.max_walk` frames.
    too_deep: u64 = 0,
    /// Time the measured thread waited for a CPU, where the sampler knows it.
    waited_ns: u64 = 0,
    mode: []const u8 = "",
};

const AllocationSite = struct {
    frame: u32,
    stack: u32,
    allocs: u64,
    requested_bytes: u64,
    moved_bytes: u64,
    peak_live_bytes: u64,
    short_lived_allocs: u64,
    is_cow_copy: bool,
};

const Workload = struct {
    index: u64,
    name: []const u8,
    kind: Kind,
    cases: []Case,
    growth: std.ArrayList(GrowthRow) = .empty,
    functions: std.ArrayList(FunctionRow) = .empty,
    /// The same over the allocation profile's requested bytes.
    alloc_functions: std.ArrayList(FunctionRow) = .empty,
    /// `ranked`'s texts, in the same order: what bench.json and the terminal
    /// show.
    findings: std.ArrayList([]const u8) = .empty,
    /// The findings, most important first.
    ranked: std.ArrayList(Finding) = .empty,
    /// The largest case with a profile.
    largest: ?usize = null,
    /// What the output should say about the declared sizes.
    notes: std.ArrayList([]const u8) = .empty,
    /// The largest allocation sites of the largest case.
    top_sites: []const Site = &.{},
    /// The case they are of: the largest with an allocation profile.
    top_sites_at: []const u8 = "",
    /// How far the profiles' stacks can be trusted (see `Attribution`).
    cpu_stacks: Attribution = .{},
    alloc_stacks: Attribution = .{},
    plan: Plan = .{ .cases = &.{}, .max_growth = null, .measure = .case },
    /// The case parameter the cases sweep, which `--sizes` replaces.
    sweep: ?[]const u8 = null,
    /// What the growth is fitted against: the swept parameter, or the first
    /// size `measure` reports.
    axis: []const u8 = "size",
    /// The headline cost against every axis.
    axes: std.ArrayList(AxisGrowth) = .empty,
    /// How the declared `max_growth` was judged.
    ceiling: CeilingVerdict = .{},
    /// Instances per case, when the cases have seeds.
    instances: usize = 0,
    sentinel_drift: ?f64 = null,
    /// The command line replaced the sizes of the cases.
    sizes_replaced: bool = false,
    /// Why the sizes of the cases show no growth, however well they are
    /// measured. For sizes that `measure` reports, known after the runs.
    sizes_fault: ?SizesFault = null,
    /// Against `--fail-on=super-linear`, in words: what grows too fast, and
    /// what could not be judged.
    super_linear: struct { over: []const u8 = "", unjudged: []const u8 = "" } = .{},
};

const AxisGrowth = struct {
    /// The parameter or size.
    name: []const u8,
    /// "case", "input" or "output".
    source: []const u8,
    /// The other parameters the fit holds fixed ("density 2"), for a grid.
    at: []const u8 = "",
    fit: ?stats.Growth = null,
    /// The fitted measurements, when they are times.
    times: ?growth_limit.Times = null,
    /// Why there is no fit.
    reason: []const u8 = "",
    /// Whether the declared `max_growth` was judged here, and exceeded.
    judged: bool = false,
    over: bool = false,
    /// Why it was not judged, and the exponent from which growth is ruled out
    /// all the same.
    unjudged: []const u8 = "",
    ruled_out: ?f64 = null,
};

const CeilingVerdict = struct {
    /// The cost grows faster than the ceiling along `axis`, beyond doubt.
    over: bool = false,
    /// It was judged along at least one axis.
    judged: bool = false,
    /// The declared sizes rule a fit out: measuring them again cannot help. It
    /// is a fault of the benchmark, and `bench` exits with 1. Not said of sizes
    /// given on the command line.
    never: bool = false,
    /// The axis it is over along, and the growth there.
    axis: []const u8 = "",
    growth: ?stats.Growth = null,
    /// When it was not judged: growth of n to this power or more is ruled out
    /// along every axis that was not.
    ruled_out: ?f64 = null,
    /// The verdict in words: the growth, a tighter ceiling it allows, or why
    /// the ceiling could not be judged. Empty only without a ceiling.
    note: []const u8 = "",
};

/// Whether a profile's per-function shares can be stated: they come from
/// stacks, and a stack that stops short of the entry point drops every
/// caller above where it stopped.
const Attribution = struct {
    /// The smallest share, over the cases with a profile, of samples (or
    /// allocations) whose stack reaches the entry point.
    complete: f64 = 1,
    /// The case with that share.
    worst_case: ?usize = null,
    profiled: bool = false,

    /// Below this share findings name no functions.
    pub const withhold_below = model.stacks_needed;
    /// Below this share findings say their shares are a lower bound.
    pub const caveat_below = 0.98;

    fn withheld(a: Attribution) bool {
        return a.profiled and a.complete < withhold_below;
    }
    fn caveat(a: Attribution) bool {
        return a.profiled and a.complete < caveat_below;
    }
};

const GrowthRow = struct {
    metric: []const u8,
    fit: stats.Growth,
    /// The median over the cases of the runs' relative spread (MAD over
    /// median). Above `max_spread` no shape is asserted for the metric.
    spread: f64 = 0,

    fn unsettled(g: GrowthRow) bool {
        return g.spread > max_spread or (busy != null and std.mem.eql(u8, g.metric, "ns"));
    }
};

/// Runs that vary more than this (relative MAD) do not settle a shape.
const max_spread = 0.1;

/// A function that carries part of a cost's growth.
const Blamed = struct {
    row: FunctionRow,
    /// Its part of the increase in cost from the smallest to the largest
    /// case, 0 to 1.
    part: f64,
    /// The line of the function where most of its cost is, in the largest case.
    line: u32,
    /// Its callers in the heaviest stack that reaches it, outermost first.
    path: []const []const u8,
};

const Severity = enum {
    /// Grows at least as n^1.5.
    major,
    /// Grows faster than linear.
    minor,
    /// No growth beyond linear, or a scenario's hot spots.
    info,
};

const Finding = struct {
    text: []const u8,
    severity: Severity,
    /// Excess over linear growth times the part of the growth the blamed
    /// functions explain: findings are ranked by it.
    score: f64,
    /// The metric that grows ("alloc_bytes", "instructions", "ns"), or ""
    /// for a scenario's hot spots.
    metric: []const u8,
    growth: ?stats.Growth,
    profile: Profile,
    blame: []const Blamed,
    /// For a finding about allocation waste: where the bytes are requested.
    sites: []const Site = &.{},
    /// The cost grows faster than the workload's declared `max_growth`.
    ceiling: bool = false,
};

const FunctionRow = struct {
    frame: u32,
    name: []const u8,
    module: []const u8,
    kind: symbols.Kind,
    decl_line: u32,
    /// `decl_line` is the lowest line seen in the function's code, not its
    /// declaration from the debug info.
    decl_inferred: bool = false,
    /// The module whose file the debug info declares `name` in, when the
    /// code's lines are in `module`: the compiler merged identical
    /// procedures, or inlined or specialized code without an inline record
    /// (roc-parser: `XmlCore.fold_source` over OFX's call line). The code is
    /// shown at its lines in `module` under that name, never as `name`
    /// declared in `module`.
    declared_in: []const u8 = "",
    per_case: []f64,
    share_largest: f64,
    fit: ?stats.Growth,
};

var host: Host = undefined;
var session: *profile_command.Session = undefined;
/// The names of every bench target in the suite, measured in this run or
/// not: a workload of an earlier run missing from it was removed or renamed.
var suite_names: []const []const u8 = &.{};

fn inSuite(name: []const u8) bool {
    for (suite_names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// One call into the target for one run of a case.
fn runOnce(index: u64, bytes: []const u8) void {
    host.reset();
    const target = host.held_target();
    const list = host.make_input(bytes);
    const started = starts;
    const stopped = stops;
    _ = profile_command.invoke(target, index, list, true);
    checkRegions(started, stopped);
}

fn checkRegions(started: u64, stopped: u64) void {
    if (starts != started + 1 or stops != stopped + 1) fail("a run measured {d} regions (expected exactly one); is it a Bench workload?", .{starts - started});
}

/// Measure the empty region: an identity `run` on an empty input through
/// the same hosted calls, so the cost of `start`, `stop` and the call into
/// `run` is known and can be subtracted from every run.
fn calibrateFloor(gpa: std.mem.Allocator) void {
    pass = .metrics;
    floor = .{};
    thread_unit_ns = native.threadUnitNs();
    const runs = 2001;
    var ins = gpa.alloc(u64, runs) catch fail("out of memory", .{});
    defer gpa.free(ins);
    var cyc = gpa.alloc(u64, runs) catch fail("out of memory", .{});
    defer gpa.free(cyc);
    var ns = gpa.alloc(u64, runs) catch fail("out of memory", .{});
    defer gpa.free(ns);
    var cpu = gpa.alloc(u64, runs) catch fail("out of memory", .{});
    defer gpa.free(cpu);
    for (0..200 + runs) |i| {
        host.reset();
        const started = starts;
        const stopped = stops;
        host.floor_run();
        checkRegions(started, stopped);
        if (i < 200) continue;
        ins[i - 200] = current.instructions;
        cyc[i - 200] = current.cycles;
        ns[i - 200] = current.ns;
        cpu[i - 200] = current.cpu_ns;
    }
    const scratch = gpa.alloc(u64, runs) catch fail("out of memory", .{});
    defer gpa.free(scratch);
    const si = stats.summarize(ins, scratch);
    floor = .{
        .instructions = @intFromFloat(si.median),
        .cycles = @intFromFloat(stats.summarize(cyc, scratch).median),
        .ns = stats.summarize(ns, scratch).mean,
        .cpu_ns = stats.summarize(cpu, scratch).median,
        .instructions_mad = si.mad,
        .runs = runs,
    };
}

/// Net instructions below this are not told from an empty run's: the
/// floor's own spread, at least a few instructions.
fn floorTolerance() f64 {
    return @max(16, 3 * floor.instructions_mad);
}

fn secondsNs(s: f64) u64 {
    return @intFromFloat(s * 1e9);
}

/// The wall-clock cap of a pass whose limit counts measured time.
fn wallCap(limit_ns: u64) u64 {
    return 3 * limit_ns;
}

fn metricsPass(gpa: std.mem.Allocator, w: *const Workload, c: *Case, o: *const Options) void {
    pass = .metrics;
    // Warm up: at least one run, then until 10 ms or 200 runs.
    const warm_start = nowNs();
    var warm: u64 = 0;
    while (warm < 1 or (warm < 200 and nowNs() - warm_start < 10 * std.time.ns_per_ms)) {
        // The first run reports the sizes `measure` reads, outside the region.
        wants_size = warm == 0 and w.plan.measure != .case;
        runOnce(w.index, c.bytes);
        wants_size = false;
        if (warm == 0) if (reported_size) |bytes| {
            c.size_bytes = bytes;
            reported_size = null;
        };
        warm += 1;
    }
    c.warmup_runs = warm;
    var series: [metric_count]std.ArrayList(u64) = undefined;
    for (&series) |*s| s.* = .empty;
    var cpu: std.ArrayList(u64) = .empty;
    const start = nowNs();
    const min_ns = secondsNs(o.min_time_s);
    const max_ns = secondsNs(o.max_time_s);
    // The limits count measured time, so an expensive setup does not starve
    // the runs; the wall-clock cap only stops a case whose setup dominates.
    const wall_cap = wallCap(max_ns);
    var usage_start: if (native.windows) void else std.c.rusage = undefined;
    const track_faults = !native.windows and std.c.getrusage(0, &usage_start) == 0;
    var measured: u64 = 0;
    while (true) {
        runOnce(w.index, c.bytes);
        for (&series, 0..) |*s, m| s.append(gpa, metricOf(current, m)) catch fail("out of memory", .{});
        cpu.append(gpa, current.cpu_ns) catch fail("out of memory", .{});
        measured += current.ns;
        const n = series[0].items.len;
        if (n >= o.max_runs) break;
        if (measured >= max_ns) break;
        if (n >= o.min_runs and measured >= min_ns) break;
        // Past the cap once there are enough runs; never past ten times it.
        const wall = nowNs() - start;
        if ((n >= o.min_runs and wall >= wall_cap) or wall >= 10 * wall_cap) {
            c.wall_capped = true;
            break;
        }
    }
    c.wall_ns = nowNs() - start;
    var usage_end: if (native.windows) void else std.c.rusage = undefined;
    if (!native.windows and track_faults and std.c.getrusage(0, &usage_end) == 0) {
        c.minor_page_faults = @intCast(@max(0, usage_end.minflt -| usage_start.minflt));
        c.major_page_faults = @intCast(@max(0, usage_end.majflt -| usage_start.majflt));
    }
    c.measured_ns = measured;
    c.runs = series[0].items.len;
    c.cpu_values = cpu.items;
    const scratch = gpa.alloc(u64, c.runs) catch fail("out of memory", .{});
    defer gpa.free(scratch);
    for (&series, 0..) |*s, m| {
        c.values[m] = s.items;
        c.summary[m] = stats.summarize(s.items, scratch);
    }
}

fn cpuPass(gpa: std.mem.Allocator, raw: *capture.RawStacks, w: *const Workload, c: *Case, o: *const Options) void {
    pass = .cpu;
    const s = session;
    const expected: usize = @intCast(@min(o.cpu_samples * 2 + 1000, 2_000_000));
    s.unwinder.stats = .{};
    sampler.install(gpa, expected, if (s.use_tables) .tables else .frame_pointers, if (s.use_tables) &s.unwinder else null) catch |err| fail("cannot install sampler: {s}", .{@errorName(err)});
    const budget = secondsNs(o.cpu_time_s);
    const start = nowNs();
    sampler.start(o.interval_us, .ticker) catch |err| fail("cannot start timer: {s}", .{@errorName(err)});
    var runs: u64 = 0;
    var measured: u64 = 0;
    while (true) {
        runOnce(w.index, c.bytes);
        runs += 1;
        measured += current.ns;
        if (@atomicLoad(u64, &sampler.stats.samples, .monotonic) >= o.cpu_samples) break;
        if (measured >= budget) break;
        if (nowNs() - start >= wallCap(budget)) {
            c.cpu_wall_capped = true;
            break;
        }
    }
    sampler.stop();
    c.cpu_wall_ns = nowNs() - start;
    c.cpu_runs = runs;
    c.interval_us = o.interval_us;
    const folded = profile_command.foldSamples(s, raw, &c.cpu_raw);
    var sizes = folded.stack_sizes;
    sizes.deinit(gpa);
    const st = sampler.stats;
    c.cpu_samples = st.samples - folded.in_boundary;
    c.cpu_outside = st.outside;
    c.cpu_incomplete = st.incomplete;
    c.unwind = .{
        .signals = st.samples + st.outside + st.dropped + st.no_context,
        .ticks = st.ticks,
        .rooted = folded.rooted,
        .incomplete = st.incomplete,
        .dropped = st.dropped,
        .elided = st.elided,
        .max_depth = st.max_depth,
        .max_stack_bytes = st.max_stack_bytes,
        .handler_ns = @intFromFloat(sampler.handlerSeconds() * 1e9),
        .rule_misses = folded.unwind_stats.rule_misses,
        .read_failures = folded.unwind_stats.read_failures,
        .guessed = folded.unwind_stats.by_source[@backingInt(unwind.Source.frame_record_guess)],
        .too_deep = folded.unwind_stats.depth_limit + st.too_deep,
        .waited_ns = st.waited_ns,
        .mode = if (s.use_tables) "unwind tables" else "frame pointers",
    };
    sampler.release(gpa);
}

fn allocPass(gpa: std.mem.Allocator, raw: *capture.RawStacks, w: *const Workload, c: *Case) void {
    pass = .allocs;
    alloc_profile.init(gpa, raw);
    alloc_profile.unwinder = if (session.use_tables) &session.unwinder else null;
    runOnce(w.index, c.bytes);
    alloc_profile.active = false;
    alloc_profile.unwinder = null;
    for (0..alloc_profile.stackCount()) |id| {
        const ps = alloc_profile.stackAt(id);
        if (ps.allocs == 0) continue;
        c.alloc_raw.put(gpa, @intCast(id), .{ ps.allocs, ps.bytes, ps.moved, alloc_profile.liveAtPeak(id), ps.short_lived }) catch fail("out of memory", .{});
    }
    c.alloc_profile_allocs = alloc_profile.totals.allocs;
    c.alloc_profile_bytes = alloc_profile.totals.bytes;
    c.alloc_incomplete = alloc_profile.totals.incomplete_stacks;
}

// ---------------------------------------------------------------------------
// Crash isolation: one child process per case
//
// Each case runs in a child forked from this process after the workloads
// are known and the unwinder is prepared, so it starts with everything set
// up and costs only the copy-on-write fork. A crash, a failed `expect`, a
// stack overflow or an out-of-memory abort ends that child alone: the case
// is marked failed with the child's own message and the bench goes on. The
// child sends its measurements back over a pipe as a flat list of words
// (runs, sample stacks and allocation stacks as return addresses, which
// mean the same in the parent because the fork keeps the address space);
// its stderr is copied through to ours and kept for the failure message.

extern "c" fn fork() c_int;
extern "c" fn close(fd: c_int) c_int;

/// Set by SIGINT or SIGTERM: the bench stops after the case that runs.
var interrupted: bool = false;

fn interrupt(_: std.c.SIG) callconv(.c) void {
    markInterrupted();
}

fn markInterrupted() callconv(.c) void {
    @atomicStore(bool, &interrupted, true, .release);
}

/// The case being run, for the host's crash message.
pub var current_case: ?[]const u8 = null;

const wire_magic: u64 = 0x524F_4353_4245_4E43; // "ROCSBENC"

const Wire = struct {
    words: std.ArrayList(u64) = .empty,
    gpa: std.mem.Allocator,

    fn put(self: *Wire, v: u64) void {
        self.words.append(self.gpa, v) catch fail("out of memory", .{});
    }
    fn putSlice(self: *Wire, vs: []const usize) void {
        self.put(vs.len);
        for (vs) |v| self.put(v);
    }
};

const Reader = struct {
    words: []const u64,
    at: usize = 0,

    fn get(self: *Reader) !u64 {
        if (self.at >= self.words.len) return error.Truncated;
        self.at += 1;
        return self.words[self.at - 1];
    }
    fn slice(self: *Reader) ![]const u64 {
        const n: usize = @intCast(try self.get());
        if (self.at + n > self.words.len) return error.Truncated;
        self.at += n;
        return self.words[self.at - n .. self.at];
    }
};

const unwind_fields = .{ "signals", "ticks", "rooted", "incomplete", "dropped", "elided", "max_depth", "max_stack_bytes", "handler_ns", "rule_misses", "read_failures", "guessed", "too_deep", "waited_ns" };

fn encodeCase(gpa: std.mem.Allocator, raw: *const capture.RawStacks, c: *const Case) []const u64 {
    var w: Wire = .{ .gpa = gpa };
    w.put(wire_magic);
    w.put(c.runs);
    w.put(c.warmup_runs);
    w.put(c.wall_ns);
    w.put(c.minor_page_faults orelse std.math.maxInt(u64));
    w.put(c.major_page_faults orelse std.math.maxInt(u64));
    for (c.values) |vs| w.putSlice(vs);
    w.putSlice(c.cpu_values);
    w.put(c.measured_ns);
    w.put(@intFromBool(c.wall_capped));
    w.put(@intFromBool(c.cpu_wall_capped));
    w.put(c.cpu_runs);
    w.put(c.cpu_wall_ns);
    w.put(c.cpu_samples);
    w.put(c.cpu_outside);
    w.put(c.cpu_incomplete);
    w.put(c.interval_us);
    inline for (unwind_fields) |f| w.put(@field(c.unwind, f));
    w.put(c.cpu_raw.count());
    for (c.cpu_raw.keys(), c.cpu_raw.values()) |id, weight| {
        w.put(weight);
        w.putSlice(raw.keys.items[id]);
    }
    w.put(c.alloc_profile_allocs);
    w.put(c.alloc_profile_bytes);
    w.put(c.alloc_incomplete);
    w.put(c.alloc_raw.count());
    for (c.alloc_raw.keys(), c.alloc_raw.values()) |id, v| {
        for (v) |metric| w.put(metric);
        w.putSlice(raw.keys.items[id]);
    }
    // The sizes `measure` reported: their length, then the bytes packed
    // eight to a word.
    w.put(c.size_bytes.len);
    var at: usize = 0;
    while (at < c.size_bytes.len) : (at += 8) {
        var word: [8]u8 = @splat(0);
        const n = @min(8, c.size_bytes.len - at);
        @memcpy(word[0..n], c.size_bytes[at .. at + n]);
        w.put(std.mem.readInt(u64, &word, .little));
    }
    w.put(wire_magic);
    return w.words.items;
}

fn decodeCase(arena: std.mem.Allocator, gpa: std.mem.Allocator, raw: *capture.RawStacks, c: *Case, words: []const u64) !void {
    var r: Reader = .{ .words = words };
    if (try r.get() != wire_magic) return error.BadMagic;
    c.runs = try r.get();
    c.warmup_runs = try r.get();
    c.wall_ns = try r.get();
    const minor_faults = try r.get();
    c.minor_page_faults = if (minor_faults == std.math.maxInt(u64)) null else minor_faults;
    const major_faults = try r.get();
    c.major_page_faults = if (major_faults == std.math.maxInt(u64)) null else major_faults;
    var longest: usize = 0;
    for (&c.values) |*vs| {
        vs.* = try arena.dupe(u64, try r.slice());
        longest = @max(longest, vs.len);
    }
    c.cpu_values = try arena.dupe(u64, try r.slice());
    c.measured_ns = try r.get();
    c.wall_capped = try r.get() != 0;
    c.cpu_wall_capped = try r.get() != 0;
    c.cpu_runs = try r.get();
    c.cpu_wall_ns = try r.get();
    c.cpu_samples = try r.get();
    c.cpu_outside = try r.get();
    c.cpu_incomplete = try r.get();
    c.interval_us = try r.get();
    inline for (unwind_fields) |f| @field(c.unwind, f) = try r.get();
    c.unwind.mode = if (session.use_tables) "unwind tables" else "frame pointers";
    const cpu_stacks = try r.get();
    for (0..@intCast(cpu_stacks)) |_| {
        const weight = try r.get();
        const id = try raw.intern(try r.slice());
        const e = try c.cpu_raw.getOrPut(gpa, id);
        if (!e.found_existing) e.value_ptr.* = 0;
        e.value_ptr.* += weight;
    }
    c.alloc_profile_allocs = try r.get();
    c.alloc_profile_bytes = try r.get();
    c.alloc_incomplete = try r.get();
    const alloc_stacks = try r.get();
    for (0..@intCast(alloc_stacks)) |_| {
        var metrics: [5]u64 = undefined;
        for (&metrics) |*metric| metric.* = try r.get();
        const id = try raw.intern(try r.slice());
        const e = try c.alloc_raw.getOrPut(gpa, id);
        if (!e.found_existing) e.value_ptr.* = @splat(0);
        for (e.value_ptr, metrics) |*total, metric| total.* += metric;
    }
    const size_len: usize = @intCast(try r.get());
    if (size_len > 1 << 20) return error.Truncated;
    const size_bytes = try arena.alloc(u8, size_len);
    var at: usize = 0;
    while (at < size_len) : (at += 8) {
        var word: [8]u8 = undefined;
        std.mem.writeInt(u64, &word, try r.get(), .little);
        const n = @min(8, size_len - at);
        @memcpy(size_bytes[at .. at + n], word[0..n]);
    }
    c.size_bytes = size_bytes;
    if (try r.get() != wire_magic) return error.BadMagic;
    const scratch = try arena.alloc(u64, longest);
    for (c.values, 0..) |vs, m| c.summary[m] = stats.summarize(vs, scratch);
}

fn runPass(gpa: std.mem.Allocator, raw: *capture.RawStacks, w: *const Workload, c: *Case, o: *const Options, what: Pass) void {
    switch (what) {
        .metrics => metricsPass(gpa, w, c, o),
        .cpu => cpuPass(gpa, raw, w, c, o),
        .allocs => allocPass(gpa, raw, w, c),
    }
}

/// How many processes the timed runs of a case are spread over. Processes of
/// one program differ by more than the runs in one of them, so the error of a
/// time is what its rounds differ by. The rounds of a sweep take every case in
/// turn, so a machine that changes speed changes all sizes alike. Five give
/// the difference between processes over the cases of a sweep at least 20
/// degrees of freedom; the measured time is that of one round five times as
/// long.
const max_rounds = 5;

/// The limits of round `round` of `count`: together the rounds have those of
/// `o`.
fn roundOptions(o: *const Options, round: u64, count: u64) Options {
    var part = o.*;
    const share: f64 = 1 / @as(f64, @floatFromInt(count));
    part.min_time_s = o.min_time_s * share;
    part.max_time_s = o.max_time_s * share;
    part.min_runs = std.math.divCeil(u64, o.min_runs, count) catch unreachable;
    part.max_runs = o.max_runs / count + @intFromBool(round < o.max_runs % count);
    return part;
}

/// Add a round to its case.
fn addRound(arena: std.mem.Allocator, c: *Case, part: *const Case, start_ms: u64) !void {
    if (part.failed) |why| {
        c.failed = why;
        c.limited = part.limited;
        c.unfinished = part.unfinished;
        return;
    }
    if (c.rounds.len == 0) {
        c.start_offset_ms = start_ms;
        c.size_bytes = part.size_bytes;
    }
    for (&c.values, part.values) |*all, more| all.* = try std.mem.concat(arena, u64, &.{ all.*, more });
    c.cpu_values = try std.mem.concat(arena, u64, &.{ c.cpu_values, part.cpu_values });
    c.runs += part.runs;
    c.warmup_runs += part.warmup_runs;
    c.wall_ns += part.wall_ns;
    c.measured_ns += part.measured_ns;
    c.wall_capped = c.wall_capped or part.wall_capped;
    if (part.minor_page_faults) |n| c.minor_page_faults = (c.minor_page_faults orelse 0) + n;
    if (part.major_page_faults) |n| c.major_page_faults = (c.major_page_faults orelse 0) + n;
    const scratch = try arena.alloc(u64, part.cpu_values.len);
    c.rounds = try std.mem.concat(arena, Round, &.{ c.rounds, &.{.{
        .start_ms = start_ms,
        .runs = part.runs,
        .cpu_ns = stats.summarize(part.cpu_values, scratch).median,
    }} });
}

/// The figures of each case from its rounds.
fn settleTimes(arena: std.mem.Allocator, cases: []Case) !void {
    const estimates = try arena.alloc(stats.Estimate, cases.len);
    const rounds = try arena.alloc([]f64, cases.len);
    for (cases, rounds) |*c, *times| {
        const scratch = try arena.alloc(u64, c.values[0].len);
        for (c.values, 0..) |vs, m| c.summary[m] = stats.summarize(vs, scratch);
        times.* = try arena.alloc(f64, if (c.failed == null) c.rounds.len else 0);
        for (times.*, 0..) |*t, i| t.* = c.rounds[i].cpu_ns;
    }
    stats.fromRounds(rounds, estimates);
    for (cases, estimates) |*c, e| {
        c.cpu_ns = e.value;
        c.cpu_error = e.err;
    }
}

/// Measure the cases of a workload in rounds, then profile each.
fn measure(arena: std.mem.Allocator, gpa: std.mem.Allocator, raw: *capture.RawStacks, w: *Workload, o: *const Options, started: u64, tty: bool) !void {
    const blanks = try arena.dupe(Case, w.cases);
    const order = try arena.alloc(usize, w.cases.len);
    for (order, 0..) |*index, i| index.* = i;
    // In ascending order, a machine that slows down over a round would read
    // as growth. The order repeats from run to run.
    var random = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(0, w.name));
    const rounds = @min(max_rounds, o.max_runs);
    for (0..rounds) |round| {
        random.random().shuffle(usize, order);
        const part = roundOptions(o, round, rounds);
        for (order) |i| {
            const c = &w.cases[i];
            if (c.failed != null) continue;
            // A case whose runs are long is done in fewer rounds.
            if (round > 0 and (c.measured_ns >= secondsNs(o.max_time_s) or c.wall_ns >= wallCap(secondsNs(o.max_time_s)))) continue;
            if (!step(c, w, i, tty)) continue;
            var one = blanks[i];
            const start_ms = (nowNs() - started) / std.time.ns_per_ms;
            runCase(arena, gpa, raw, w, &one, &part, .metrics);
            try addRound(arena, c, &one, start_ms);
            ended(c);
        }
    }
    try settleTimes(arena, w.cases);
    const profiles_started = nowNs();
    for (w.cases, 0..) |*c, i| {
        for ([_]Pass{ .cpu, .allocs }) |what| {
            if (c.failed != null or !(if (what == .cpu) o.cpu else o.allocs)) continue;
            if (!step(c, w, i, tty)) continue;
            var one = blanks[i];
            const left = o.profile_time_s - @as(f64, @floatFromInt(nowNs() - profiles_started)) / std.time.ns_per_s;
            var limits = o.*;
            limits.timeout_s = @min(caseTimeout(o), left);
            if (left > 0) runCase(arena, gpa, raw, w, &one, &limits, what) else {
                one.failed = "had no time left";
                one.limited = true;
            }
            try addProfile(arena, c, &one, what);
            ended(c);
        }
        if (suite_wire.active()) emitSuiteCase(w, c, i) catch |err| fail("cannot record case: {s}", .{@errorName(err)});
    }
}

/// Say what is measured next. False when nothing is, after an interrupt.
fn step(c: *Case, w: *const Workload, index: usize, tty: bool) bool {
    if (@atomicLoad(bool, &interrupted, .acquire)) {
        c.failed = if (c.runs == 0) "not run: the bench was interrupted" else "interrupted while it was measured";
        c.unfinished = true;
        return false;
    }
    if (tty) {
        var b: [256]u8 = undefined;
        writeFd(1, std.fmt.bufPrint(&b, "\r  running {s} / {s} ...\x1b[K", .{ w.name, c.label }) catch "");
    }
    bench_serve.progress("case\t{d}\t{d}\t{s}", .{ index, w.cases.len, c.label });
    return true;
}

fn ended(c: *Case) void {
    const why = c.failed orelse return;
    if (@atomicLoad(bool, &interrupted, .acquire)) {
        c.failed = "interrupted while it ran";
        c.unfinished = true;
    }
    bench_serve.progress("failed\t{s}\t{s}", .{ c.label, why });
}

/// Say that a case has no such profile. `why` goes on from "the recording".
fn missProfile(arena: std.mem.Allocator, c: *Case, what: Pass, why: []const u8) !void {
    c.profile_missing = try std.fmt.allocPrint(arena, "{s}{s}the {s} profile is missing: roc-star's own recording of the stacks {s}", .{ c.profile_missing, if (c.profile_missing.len == 0) "" else "; ", if (what == .cpu) "CPU" else "allocation", why });
}

/// Add a profile to its case. A case stopped while roc-star recorded its
/// stacks has not failed: its own runs were measured in the same limits.
fn addProfile(arena: std.mem.Allocator, c: *Case, part: *const Case, what: Pass) !void {
    if (part.failed) |why| {
        if (part.limited) try missProfile(arena, c, what, why) else c.failed = why;
        return;
    }
    if (what == .cpu) {
        c.cpu_runs = part.cpu_runs;
        c.cpu_wall_ns = part.cpu_wall_ns;
        c.cpu_wall_capped = part.cpu_wall_capped;
        c.cpu_samples = part.cpu_samples;
        c.cpu_outside = part.cpu_outside;
        c.cpu_incomplete = part.cpu_incomplete;
        c.interval_us = part.interval_us;
        c.unwind = part.unwind;
        c.cpu_raw = part.cpu_raw;
    } else {
        c.alloc_raw = part.alloc_raw;
        c.alloc_profile_allocs = part.alloc_profile_allocs;
        c.alloc_profile_bytes = part.alloc_profile_bytes;
        c.alloc_incomplete = part.alloc_incomplete;
    }
}

const WindowsJob = @import("../windows_job.zig");
const memory_limit = @import("../memory_limit.zig");
const CaseRequest = struct {
    index: u64,
    label: []const u8,
    bytes: []const u8,
    min_runs: u64,
    max_runs: u64,
    min_time_s: f64,
    max_time_s: f64,
    cpu_samples: u64,
    cpu_time_s: f64,
    interval_us: u32,
    memory_limit: u64,
    what: Pass,
};

fn windowsWorker(arena: std.mem.Allocator, gpa: std.mem.Allocator) !noreturn {
    const req = try WindowsJob.receive(CaseRequest, arena);
    if (req.index >= host.target_count()) return error.InvalidWorkload;
    const w: Workload = .{
        .index = req.index,
        .name = host.name(arena, req.index),
        .kind = host.kind(req.index) orelse return error.InvalidWorkload,
        .cases = &.{},
        .axis = "size",
        .plan = host.plan(arena, req.index),
    };
    var c: Case = .{ .label = req.label, .bytes = req.bytes, .size = null };
    current_case = c.label;
    if (req.what != .metrics) session = profile_command.openSession(arena, &.{});
    armed = true;
    // Only timed runs have the cost of an empty one taken off.
    if (req.what == .metrics) calibrateFloor(gpa);
    var raw = capture.RawStacks.init(gpa);
    host.hold(req.memory_limit);
    runPass(gpa, &raw, &w, &c, &.{
        .min_runs = req.min_runs,
        .max_runs = req.max_runs,
        .min_time_s = req.min_time_s,
        .max_time_s = req.max_time_s,
        .cpu_samples = req.cpu_samples,
        .cpu_time_s = req.cpu_time_s,
        .interval_us = req.interval_us,
    }, req.what);
    sendCase(1, gpa, &raw, &c);
    std.c._exit(0);
}

/// Write what the process of a case measured: when its work was done, at once,
/// and then the rest.
fn sendCase(fd: c_int, gpa: std.mem.Allocator, raw: *const capture.RawStacks, c: *const Case) void {
    writeFd(fd, std.mem.asBytes(&nowNs()));
    writeFd(fd, std.mem.sliceAsBytes(encodeCase(gpa, raw, c)));
}

/// The time at the start of what `sendCase` wrote, when that has arrived.
fn doneAt(received: []const u8) ?u64 {
    return if (received.len < 8) null else std.mem.readInt(u64, received[0..8], .native);
}

/// How long one case may take, from the start of its process to the end of its
/// work. The times of the case decide, not when this process looks: a case that
/// was done in time is not late for being noticed late, and one that was not is
/// late although it is over by then.
const Deadline = struct {
    started_ns: u64,
    limit_ns: u64,

    /// How long after the limit the word of a case that was done in time may
    /// take to arrive.
    const notice_ns = 100 * std.time.ns_per_ms;

    fn of(started_ns: u64, o: *const Options) Deadline {
        return .{ .started_ns = started_ns, .limit_ns = secondsNs(caseTimeout(o)) };
    }

    /// `done_ns` is when its work was done, null until the case says so.
    fn state(d: Deadline, now_ns: u64, done_ns: ?u64) enum { open, met, late } {
        if (done_ns) |done| return if (done -| d.started_ns <= d.limit_ns) .met else .late;
        return if (now_ns -| d.started_ns <= d.limit_ns +| notice_ns) .open else .late;
    }

    /// How long to wait for the case before looking again: not past a time
    /// that decides.
    fn waitMs(d: Deadline, now_ns: u64) u31 {
        const used = now_ns -| d.started_ns;
        const end = if (used < d.limit_ns) d.limit_ns else d.limit_ns +| notice_ns;
        return @intCast(std.math.clamp((end -| used) / std.time.ns_per_ms, 1, 100));
    }

    fn words(arena: std.mem.Allocator, o: *const Options) []const u8 {
        return std.fmt.allocPrint(arena, "timed out after {d:.0} s (--timeout)", .{caseTimeout(o)}) catch "timed out";
    }
};

fn windowsCase(arena: std.mem.Allocator, gpa: std.mem.Allocator, raw: *capture.RawStacks, w: *const Workload, c: *Case, o: *const Options, what: Pass) !void {
    var job: WindowsJob = .{ .memory_limit = processLimit(o, what), .out_cap = 512 << 20 };
    defer job.deinit(gpa);
    try job.request(arena, &.{ session.executable, "bench", "__windows_case" }, CaseRequest{
        .index = w.index,
        .label = c.label,
        .bytes = c.bytes,
        .min_runs = o.min_runs,
        .max_runs = o.max_runs,
        .min_time_s = o.min_time_s,
        .max_time_s = o.max_time_s,
        .cpu_samples = o.cpu_samples,
        .cpu_time_s = o.cpu_time_s,
        .interval_us = o.interval_us,
        .memory_limit = memoryLimit(o),
        .what = what,
    });
    const deadline = Deadline.of(job.started_ns, o);
    var late = false;
    while (job.running()) {
        if (@atomicLoad(bool, &interrupted, .acquire)) job.cancel();
        job.poll(gpa);
        // One that was cancelled, or failed by itself, says so instead.
        late = deadline.state(nowNs(), doneAt(job.out.items)) == .late and (late or job.running() or job.succeeded());
        if (late) job.kill(gpa);
        if (job.running()) native.Sleep(2);
    }
    writeFd(2, job.messages.items);
    if (late or !job.succeeded()) {
        var buf: [128]u8 = undefined;
        c.limited = late or job.over_limit;
        c.unfinished = late;
        if (late) {
            c.failed = Deadline.words(arena, o);
        } else if (job.over_limit and what == .metrics) {
            settleProcessLimit(arena, c, job.messages.items);
        } else if (job.over_limit) {
            c.failed = failureWords(arena, job.messages.items, try arena.dupe(u8, job.outcome(&buf)));
        } else settleEnd(arena, c, if (job.status) |code| .{ .exit = code } else null, job.messages.items, try arena.dupe(u8, job.outcome(&buf)));
        return;
    }
    if (job.out.items.len < 8 or job.out.items.len % 8 != 0) return error.Truncated;
    const words = try arena.alloc(u64, job.out.items.len / 8);
    @memcpy(std.mem.sliceAsBytes(words), job.out.items);
    try decodeCase(arena, gpa, raw, c, words[1..]);
}

/// Run one pass of a case in a child process; a crash marks the case failed.
fn runCase(arena: std.mem.Allocator, gpa: std.mem.Allocator, raw: *capture.RawStacks, w: *const Workload, c: *Case, o: *const Options, what: Pass) void {
    current_case = std.fmt.allocPrint(arena, "{s} / {s}", .{ w.name, c.label }) catch "";
    defer current_case = null;
    if (o.in_process) {
        // A crash ends this process: name the case first, so the last line
        // before the crash says which one it was.
        var b: [512]u8 = undefined;
        writeFd(2, std.fmt.bufPrint(&b, "bench: measuring {s} in this process\n", .{current_case.?}) catch "");
        runPass(gpa, raw, w, c, o, what);
        return;
    }
    if (native.windows) {
        windowsCase(arena, gpa, raw, w, c, o, what) catch |err| {
            c.failed = @errorName(err);
        };
        return;
    }
    var data: [2]c_int = undefined;
    var err: [2]c_int = undefined;
    if (std.c.pipe(&data) != 0 or std.c.pipe(&err) != 0) fail("cannot create a pipe for the case's process", .{});
    const started = nowNs();
    const pid = fork();
    if (pid < 0) fail("cannot start a process for {s}", .{current_case.?});
    if (pid == 0) {
        _ = close(data[0]);
        _ = close(err[0]);
        _ = std.c.dup2(err[1], 2);
        _ = close(err[1]);
        // The child dies of a Ctrl-C as any program does; the parent reports.
        var default: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.DFL }, .mask = undefined, .flags = 0 };
        _ = std.c.sigemptyset(&default.mask);
        _ = std.c.sigaction(.INT, &default, null);
        _ = std.c.sigaction(.TERM, &default, null);
        // The counters must count this process, not the parent.
        counters.afterFork();
        host.hold(memoryLimit(o));
        runPass(gpa, raw, w, c, o, what);
        sendCase(data[1], gpa, raw, c);
        std.c._exit(0);
    }
    _ = close(data[1]);
    _ = close(err[1]);
    var received: std.ArrayList(u8) = .empty;
    var messages: std.ArrayList(u8) = .empty;
    var fds = [2]std.c.pollfd{ .{ .fd = data[0], .events = std.c.POLL.IN, .revents = 0 }, .{ .fd = err[0], .events = std.c.POLL.IN, .revents = 0 } };
    var open: usize = 2;
    var chunk: [65536]u8 = undefined;
    // The child is watched while it runs: a case that runs past the
    // timeout is killed and reported. It counts what Roc holds itself, and is
    // killed for its memory only when the rest of its process runs away.
    const deadline = Deadline.of(started, o);
    const limit_bytes = processLimit(o, what);
    var over_memory = false;
    var stopped: ?[]const u8 = null;
    var late = false;
    while (open > 0) {
        if (stopped == null) {
            if (@atomicLoad(bool, &interrupted, .acquire)) {
                stopped = "interrupted while it ran";
            } else if (deadline.state(nowNs(), doneAt(received.items)) == .late) {
                stopped = Deadline.words(arena, o);
                late = true;
            } else if (residentBytes(pid)) |rss| if (rss > limit_bytes) {
                stopped = std.fmt.allocPrint(arena, "exceeded the memory limit: {s} resident against {s} (--memory-limit)", .{ agent.fmtBytes(arena, @floatFromInt(rss)), agent.fmtBytes(arena, @floatFromInt(limit_bytes)) }) catch "exceeded the memory limit";
                over_memory = true;
            };
            if (stopped != null) {
                c.limited = !@atomicLoad(bool, &interrupted, .acquire);
                _ = std.c.kill(pid, .KILL);
            }
        }
        if (std.c.poll(&fds, fds.len, deadline.waitMs(nowNs())) <= 0) continue;
        for (&fds, 0..) |*f, i| {
            if (f.fd < 0 or f.revents == 0) continue;
            const n = std.c.read(f.fd, &chunk, chunk.len);
            if (n <= 0) {
                _ = close(f.fd);
                f.fd = -1;
                open -= 1;
                continue;
            }
            const got = chunk[0..@intCast(n)];
            if (i == 0) {
                received.appendSlice(gpa, got) catch fail("out of memory", .{});
            } else {
                // The child's own messages (dbg output, a crash) go on to
                // the terminal as they would without the fork.
                writeFd(2, got);
                messages.appendSlice(arena, got) catch {};
            }
        }
    }
    defer received.deinit(gpa);
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) < 0) {}
    const st: u32 = @bitCast(status);
    const exited_ok = std.c.W.IFEXITED(st) and std.c.W.EXITSTATUS(st) == 0;
    // It may have ended before it was looked at.
    if (doneAt(received.items)) |done| if (stopped == null and deadline.state(done, done) == .late) {
        stopped = Deadline.words(arena, o);
        late = true;
    };
    if (late) {
        c.failed = stopped;
        c.limited = true;
        c.unfinished = true;
        return;
    }
    if (exited_ok and received.items.len >= 8 and received.items.len % 8 == 0) {
        const words = std.mem.bytesAsSlice(u64, received.items[8..]);
        const aligned = arena.alloc(u64, words.len) catch fail("out of memory", .{});
        for (words, 0..) |v, i| aligned[i] = v;
        if (decodeCase(arena, gpa, raw, c, aligned)) |_| return else |e| {
            c.failed = std.fmt.allocPrint(arena, "ended without an answer: the case's process sent incomplete results ({s})", .{@errorName(e)}) catch "ended without an answer: incomplete results";
            c.unfinished = true;
            return;
        }
    }
    if (over_memory and what == .metrics) {
        settleProcessLimit(arena, c, messages.items);
    } else if (stopped) |why| {
        c.failed = why;
    } else settleEnd(arena, c, exit_cause.Status.of(st), messages.items, exitWords(arena, st));
}

/// A case whose process ended by itself, and not with status 0. It has failed
/// only if the process said so or its own code broke.
fn settleEnd(arena: std.mem.Allocator, c: *Case, status: ?exit_cause.Status, messages: []const u8, how: []const u8) void {
    const words = failureWords(arena, messages, how);
    const cause = exit_cause.cause(status, failureLine(messages) != null);
    c.unfinished = cause != .target;
    c.failed = switch (cause) {
        .target => words,
        .outside => std.fmt.allocPrint(arena, "stopped from outside: {s}", .{words}) catch "stopped from outside: it did not end by itself",
        .clean, .unknown => std.fmt.allocPrint(arena, "ended without an answer: {s}", .{words}) catch "ended without an answer: it did not say why",
    };
}

/// A case whose process was stopped for memory that is not Roc's. Nothing is
/// known of its code, unless it failed by itself just before.
fn settleProcessLimit(arena: std.mem.Allocator, c: *Case, messages: []const u8) void {
    if (failureLine(messages) != null) return settleEnd(arena, c, .{ .exit = 1 }, messages, "exit code 1");
    c.unfinished = true;
    c.failed = "stopped from outside: its process ran away with the machine's memory, while Roc held no more than --memory-limit allows; the rest is its stack or roc-star's own records";
}

/// The line in which a case's process names its own failure.
fn failureLine(messages: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, messages, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        for ([_][]const u8{ "[roc crashed]", "[roc expect failed]", "roc-star bench:", memory_limit.mark }) |start| if (std.mem.startsWith(u8, line, start)) return line;
    }
    return null;
}

/// Seconds one case may take: `--timeout`, else ten times the time the
/// passes ask for, at least five minutes.
fn caseTimeout(o: *const Options) f64 {
    if (o.timeout_s) |t| return t;
    return @max(300, 10 * (o.max_time_s * 3 + o.cpu_time_s * 3 + 1));
}

/// Bytes Roc may hold at once for a case: `--memory-limit` (MB, 0 for no
/// limit), else half the machine's memory.
fn memoryLimit(o: *const Options) u64 {
    if (o.memory_limit_mb) |mb| return if (mb == 0) std.math.maxInt(u64) else mb *| (1024 * 1024);
    return physicalMemory() / 2;
}

/// Bytes the process of a case may hold before it is killed. In a timed run
/// that only stops a runaway that Roc's allocations do not show: the process
/// also keeps up to 512 MiB of freed blocks for the next run, its stack and
/// roc-star's records, and when it is looked at depends on the clock. A profile
/// is roc-star's own record of the stacks, so the limit itself holds for it.
fn processLimit(o: *const Options, what: Pass) u64 {
    return memoryLimit(o) +| (if (what == .metrics) @min(1 << 30, physicalMemory() / 4) else 0);
}

fn physicalMemory() u64 {
    if (native.windows) return native.star_memory();
    if (@import("builtin").os.tag.isDarwin()) {
        var size: u64 = 0;
        var len: usize = @sizeOf(u64);
        if (std.c.sysctlbyname("hw.memsize", &size, &len, null, 0) == 0) return size;
        return 8 << 30;
    }
    // glibc and musl: _SC_PHYS_PAGES 85, _SC_PAGESIZE 30.
    const pages = sysconf_raw(85);
    const page = sysconf_raw(30);
    if (pages <= 0 or page <= 0) return 8 << 30;
    return @as(u64, @intCast(pages)) * @as(u64, @intCast(page));
}

extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *anyopaque) c_int;
extern "c" fn sysconf(name: c_int) c_long;
fn sysconf_raw(name: c_int) c_long {
    return sysconf(name);
}

/// The memory a child holds now: its physical footprint on macOS, its
/// resident set on Linux; null when it cannot be read.
fn residentBytes(pid: c_int) ?u64 {
    if (@import("builtin").os.tag.isDarwin()) {
        // rusage_info_v2: ri_phys_footprint is the 8th 64-bit field after
        // the 16-byte uuid.
        var info: [64]u64 = undefined;
        if (proc_pid_rusage(pid, 2, &info) != 0) return null;
        return info[2 + 7];
    }
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/statm", .{pid}, 0) catch return null;
    const file = native.fopen(path.ptr, "rb") orelse return null;
    defer _ = std.c.fclose(file);
    var buf: [128]u8 = undefined;
    const n = std.c.fread(&buf, 1, buf.len, file);
    var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
    _ = it.next() orelse return null;
    const pages = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    const page_size = sysconf_raw(30);
    if (page_size <= 0) return null;
    return pages *| @as(u64, @intCast(page_size));
}

/// What a signal that ended a case most likely means.
fn signalWords(sig: u32) []const u8 {
    return switch (sig) {
        4 => "SIGILL: an illegal instruction",
        5 => "SIGTRAP: a trap, such as a failed safety check",
        6 => "SIGABRT: aborted",
        8 => "SIGFPE: an arithmetic error",
        9 => "SIGKILL: killed, by the system (out of memory?) or by hand",
        10 => "SIGBUS: a bus error, often a stack overflow past the guard page",
        11 => "SIGSEGV: a segmentation fault, often a stack overflow past the guard page",
        else => "a signal",
    };
}

/// How a child ended, from its wait status.
fn exitWords(arena: std.mem.Allocator, status: u32) []const u8 {
    return if (std.c.W.IFSIGNALED(status))
        std.fmt.allocPrint(arena, "killed by signal {d}, {s}", .{ @backingInt(std.c.W.TERMSIG(status)), signalWords(@intCast(@backingInt(std.c.W.TERMSIG(status)))) }) catch "killed by a signal"
    else
        std.fmt.allocPrint(arena, "exit code {d}", .{std.c.W.EXITSTATUS(status)}) catch "failed";
}

/// Where a child was, the line of its stderr that says why it stopped, and
/// `how` it stopped.
fn failureWords(arena: std.mem.Allocator, stderr_text: []const u8, how: []const u8) []const u8 {
    var last: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, stderr_text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (line.len == 0 or std.mem.startsWith(u8, line, "[roc-star bench] the case that failed")) continue;
        last = line;
    }
    const text = failureLine(stderr_text) orelse last orelse return how;
    const capped = if (text.len > 400) text[0..400] else text;
    const where: []const u8 = if (std.mem.indexOf(u8, stderr_text, " (in setup)") != null) "in setup: " else if (std.mem.indexOf(u8, stderr_text, " (in run)") != null) "in run: " else "";
    return std.fmt.allocPrint(arena, "{s}{s} ({s})", .{ where, capped, how }) catch capped;
}

// ---------------------------------------------------------------------------
// Analysis

const FnKey = struct { name: []const u8, module: []const u8 };

fn isAnalysed(kind: symbols.Kind) bool {
    return kind == .roc or kind == .platform or kind == .builtin;
}

/// Harness frames: the platform glue every sample passes through.
fn isHarness(f: model.FrameKey) bool {
    const glue = [_][]const u8{ "Bench", "Fuzz", "Star", "Target", "main" };
    if (f.kind != .platform) return false;
    // So called where the application has a module of the name.
    const module = if (std.mem.startsWith(u8, f.module, "platform ")) f.module["platform ".len..] else f.module;
    for (glue) |m| if (std.mem.eql(u8, module, m)) return true;
    return false;
}

fn mergeWeights(arena: std.mem.Allocator, table: *model.Table, raw: *const capture.RawStacks, keys: []const u32, weights: []const u64) ![]const [2]u64 {
    var merged: std.AutoArrayHashMapUnmanaged(u32, u64) = .empty;
    for (keys, weights) |k, v| {
        if (v == 0) continue;
        const id = try table.stack(raw.keys.items[k]);
        const e = try merged.getOrPut(arena, id);
        if (!e.found_existing) e.value_ptr.* = 0;
        e.value_ptr.* += v;
    }
    const out = try arena.alloc([2]u64, merged.count());
    for (merged.keys(), merged.values(), 0..) |k, v, i| out[i] = .{ k, v };
    std.mem.sort([2]u64, out, {}, struct {
        fn less(_: void, x: [2]u64, y: [2]u64) bool {
            return x[0] < y[0];
        }
    }.less);
    return out;
}

fn symbolize(arena: std.mem.Allocator, table: *model.Table, raw: *const capture.RawStacks, c: *Case) !void {
    c.cpu = try mergeWeights(arena, table, raw, c.cpu_raw.keys(), c.cpu_raw.values());
    c.cpu_total = 0;
    for (c.cpu) |wt| c.cpu_total += wt[1];
    const n = c.alloc_raw.count();
    const a = try arena.alloc(u64, n);
    const b = try arena.alloc(u64, n);
    for (c.alloc_raw.values(), 0..) |v, i| {
        a[i] = v[0];
        b[i] = v[1];
    }
    c.allocs = try mergeWeights(arena, table, raw, c.alloc_raw.keys(), a);
    c.alloc_bytes = try mergeWeights(arena, table, raw, c.alloc_raw.keys(), b);
    if (suite_wire.active()) {
        var sites: std.ArrayList(AllocationSite) = .empty;
        for (c.alloc_raw.keys(), c.alloc_raw.values()) |key, v| {
            const stack = try table.stack(raw.keys.items[key]);
            const frames = table.stacks()[stack];
            if (frames.len == 0) continue;
            var blame = frames[frames.len - 1];
            var cow = false;
            for (frames) |frame| {
                const info = table.frames()[frame];
                if (info.kind == .roc) blame = frame;
                cow = cow or isUniquenessCopy(info.name);
            }
            try sites.append(arena, .{ .frame = blame, .stack = stack, .allocs = v[0], .requested_bytes = v[1], .moved_bytes = v[2], .peak_live_bytes = v[3], .short_lived_allocs = v[4], .is_cow_copy = cow });
        }
        c.alloc_sites = sites.items;
    }
}

/// The headline cost of a case: median instructions when the counters
/// work, else median ns.
fn headline(c: *const Case) f64 {
    if (counters.available and c.summary[1].median > 0) return c.summary[1].median;
    return c.summary[0].median;
}

/// What a growth limit is judged on, in words. A time is that of the CPU: it
/// stands still while the measured thread waits.
fn judgedName() []const u8 {
    return if (counters.available) "instructions" else "ns of CPU time";
}

fn headlineName() []const u8 {
    return if (counters.available) "instructions" else "ns";
}

/// Fewer CPU samples than this in a case: its shares are not shown.
const min_shown_samples = 50;

/// What the timing of each case needs said: setup that dominates the wall
/// time, a pass cut short by its wall-clock cap, runs too short to sample.
fn caseNotes(arena: std.mem.Allocator, w: *Workload) !void {
    for (w.cases) |*c| if (c.profile_missing.len > 0) {
        try w.notes.append(arena, try std.fmt.allocPrint(arena, "at {s}, {s}; the times and counts there are complete", .{ sizeLabel(arena, c), c.profile_missing }));
    };
    var capped: std.ArrayList(u8) = .empty;
    var sparse: std.ArrayList(u8) = .empty;
    var short_runs = false;
    var worst_setup: ?usize = null;
    var worst_per_run: f64 = 0;
    for (w.cases, 0..) |*c, i| {
        if (c.failed != null or c.runs == 0) continue;
        const outside = @as(f64, @floatFromInt(c.wall_ns -| c.measured_ns)) / @as(f64, @floatFromInt(c.runs));
        const inside = @as(f64, @floatFromInt(c.measured_ns)) / @as(f64, @floatFromInt(c.runs));
        // Only a setup that is long in itself is worth a word: around a
        // near-free run, the runner's own microsecond is always most.
        if (outside >= 10_000 and outside >= 10 * inside and outside > worst_per_run) {
            worst_per_run = outside;
            worst_setup = i;
        }
        if (c.wall_capped or c.cpu_wall_capped) try capped.print(arena, "{s}{s}", .{ if (capped.items.len == 0) "" else ", ", sizeLabel(arena, c) });
        if (c.cpu_runs > 0 and c.cpu_total < min_shown_samples) {
            try sparse.print(arena, "{s}{s} ({d})", .{ if (sparse.items.len == 0) "" else ", ", sizeLabel(arena, c), c.cpu_total });
            if (counters.available and c.summary[1].median < 2000) short_runs = true;
        }
    }
    if (worst_setup) |i| {
        const c = &w.cases[i];
        try w.notes.append(arena, try std.fmt.allocPrint(arena, "setup takes {s} per run at {s}, against {s} measured; the time limits count measured time only", .{ agent.fmtDuration(arena, worst_per_run), sizeLabel(arena, c), caseValue(arena, c, 0) }));
    }
    // A run's instruction count repeats exactly unless the kernel works
    // for it (pages mapped and zeroed on first touch, counted on macOS).
    var varying: std.ArrayList(u8) = .empty;
    for (w.cases) |*c| {
        if (c.failed != null or !counters.available or c.summary[1].median <= 0 or c.instances.len > 0) continue;
        const spread = c.summary[1].mad / c.summary[1].median;
        if (spread > 0.01) try varying.print(arena, "{s}{s} (+-{d:.1}%)", .{ if (varying.items.len == 0) "" else ", ", sizeLabel(arena, c), spread * 100 });
    }
    if (varying.items.len > 0) try w.notes.append(arena, try std.fmt.allocPrint(arena, "instructions vary between runs at {s}: usually kernel work for fresh memory (mapping and zeroing pages), which {s}; treat steps there with care", .{ varying.items, if (@import("builtin").os.tag == .macos) "the macOS count includes" else "Linux does not count, so look for other causes" }));
    if (capped.items.len > 0) try w.notes.append(arena, try std.fmt.allocPrint(arena, "timing or sampling stopped at the wall-clock cap (three times the limit) before the measured-time limit at {s}", .{capped.items}));
    if (sparse.items.len > 0) try w.notes.append(arena, try std.fmt.allocPrint(arena, "too few CPU samples to show shares at {s}{s}", .{ sparse.items, if (short_runs) "; a run is a few hundred instructions, below what sampling resolves" else "; raise --cpu-samples or --cpu-time" }));
}

/// The median over the measured cases of MAD / median for metric `m`.
fn medianSpread(arena: std.mem.Allocator, cases: []const Case, m: usize) f64 {
    var xs: std.ArrayList(f64) = .empty;
    for (cases) |c| {
        // An aggregated case's spread is its instances', which the fit
        // takes as noise; it is not run-to-run noise.
        if (c.failed != null or c.summary[m].median <= 0 or c.instances.len > 0) continue;
        xs.append(arena, c.summary[m].mad / c.summary[m].median) catch return 0;
    }
    if (xs.items.len == 0) return 0;
    std.mem.sort(f64, xs.items, {}, std.sort.asc(f64));
    return xs.items[xs.items.len / 2];
}

/// Instructions a run's count can move between processes with no change in
/// code (observed 40-70 on runs of a few hundred).
fn instructionJitter() f64 {
    return if (builtin.os.tag == .macos) @max(16, 3 * floor.instructions_mad) else 3 * floor.instructions_mad;
}

/// The relative standard error of a case's median: the runs' spread (MAD
/// scaled to a standard deviation) over the square root of their count.
fn medianNoise(c: *const Case, metric: usize) f64 {
    const s = c.summary[metric];
    if (s.median <= 0 or s.n == 0) return 0;
    if (c.suite_summary[metric]) |summary| {
        const lo = summary.ci_low orelse return 0;
        const hi = summary.ci_high orelse return 0;
        return @max(s.median - lo, hi - s.median) / (1.96 * s.median);
    }
    return 1.4826 * s.mad / s.median * 1.2533 / @sqrt(@as(f64, @floatFromInt(s.n)));
}

/// How far a case's median can be from the one another run of it would give,
/// relative to it: what `medianNoise` sees in this run, and what one run
/// cannot see. For a time that is its variation between processes and half a
/// tick of the clock, for instructions the jitter between processes.
fn caseNoise(c: *const Case, metric: usize) f64 {
    const median = c.summary[metric].median;
    if (median <= 0) return 0;
    const seen = if (metric == 0) @max(medianNoise(c, 0), c.cpu_error) else medianNoise(c, metric);
    return seen + switch (metric) {
        0 => stats.time_noise + clock_tick_ns / (2 * median),
        1 => instructionJitter() / median,
        else => 0,
    };
}

/// Below a microsecond a time is a few ticks of the clock, and the reading of
/// the clock is part of it: no shape can be told from it. Returns why.
fn timesTooShort(arena: std.mem.Allocator, cases: []const Case) !?[]const u8 {
    var longest_ns: f64 = 0;
    for (cases) |c| if (c.failed == null) {
        longest_ns = @max(longest_ns, c.summary[0].median);
    };
    const measured = for (cases) |c| {
        if (c.failed == null) break true;
    } else false;
    if (!measured or longest_ns >= 1000) return null;
    if (longest_ns == 0) return try std.fmt.allocPrint(arena, "each run is shorter than one tick of the {d:.0} ns clock: {s}", .{ clock_tick_ns, longer_runs });
    return try std.fmt.allocPrint(arena, "the longest case takes {s}, a few ticks of the {d:.1} ns clock: {s}", .{ agent.fmtDuration(arena, longest_ns), clock_tick_ns, longer_runs });
}

fn analyse(arena: std.mem.Allocator, table: *model.Table, w: *Workload) !void {
    const cases = w.cases;
    var in_fit: usize = 0;
    for (cases) |c| in_fit += @intFromBool(c.in_fit and c.size != null);
    if (w.plan.measure != .case) w.sizes_fault = try sizesFault(arena, w);
    const sized = w.kind == .workload and in_fit >= stats.min_sizes;
    // A case off the fit's slice of a grid has size 0, which every fit
    // leaves out.
    const sizes = try arena.alloc(f64, cases.len);
    for (cases, 0..) |c, i| sizes[i] = if (c.in_fit) @floatFromInt(c.size orelse 0) else 0;
    // A run the floor's spread cannot tell from an empty one.
    if (counters.available) for (cases) |*c| {
        if (c.failed == null and c.summary[1].median <= floorTolerance()) c.at_floor = true;
    };

    if (sized) {
        const values = try arena.alloc(f64, cases.len);
        const noise = try arena.alloc(f64, cases.len);
        const too_short = try timesTooShort(arena, cases);
        if (too_short) |why| try w.notes.append(arena, try std.fmt.allocPrint(arena, "time is not fitted: {s}", .{why}));
        for (metric_names, 0..) |m, mi| {
            if ((mi == 1 or mi == 2) and !counters.available) continue;
            if (mi == 0 and too_short != null) continue;
            for (cases, 0..) |c, i| {
                values[i] = if (c.failed != null) 0 else c.summary[mi].median;
                noise[i] = caseNoise(&c, mi);
            }
            if (stats.fitWithNoise(sizes, values, noise)) |f| try w.growth.append(arena, .{ .metric = m, .fit = f, .spread = medianSpread(arena, cases, mi) });
        }
    }
    try caseNotes(arena, w);
    if (counters.available) if (growthOf(w, "ns")) |t| if (growthOf(w, "instructions")) |ins| {
        if (t.superLinear() != ins.superLinear() or @abs(powerOf(t) - powerOf(ins)) > 0.3) {
            try w.notes.append(arena, try std.fmt.allocPrint(arena, "time grows {s} while instructions grow {s}; findings use instructions, which repeat from run to run; time growth beyond them comes from memory effects (caches, page faults) or a busy machine", .{ try growPhrase(arena, t, null), try growPhrase(arena, ins, null) }));
        }
    };
    if (w.kind == .workload and w.growth.items.len == 0) {
        if (w.sizes_fault) |fault| {
            try w.notes.append(arena, try std.fmt.allocPrint(arena, "growth is not fitted: {s}{s}", .{ fault.why, if (w.sizes_replaced) "" else fault.advice }));
        } else {
            var listed: std.ArrayList(u8) = .empty;
            for (cases, 0..) |c, i| try listed.print(arena, "{s}{d}{s}", .{ if (i == 0) "" else ", ", c.size orelse 0, if (c.failed == null) "" else if (c.unfinished) " (not judged)" else " (failed)" });
            try w.notes.append(arena, try std.fmt.allocPrint(arena, "growth is not fitted: too few values of {s} were measured ({s}), and " ++ sizes_needed, .{ w.axis, listed.items }));
        }
    }
    var floored: std.ArrayList(u8) = .empty;
    for (cases) |*c| if (c.at_floor) try floored.print(arena, "{s}{s}", .{ if (floored.items.len == 0) "" else ", ", sizeLabel(arena, c) });
    if (floored.items.len > 0) try w.notes.append(arena, try std.fmt.allocPrint(arena, "not distinguishable from an empty run at {s}: the run costs at most {d:.0} instructions more than an empty `run` (the floor, {d} instructions, is subtracted)", .{ floored.items, floorTolerance(), floor.instructions }));
    if (w.instances > 1) {
        var spread: std.ArrayList(u8) = .empty;
        const m = metricIndex(headlineName());
        for (cases) |*c| {
            if (c.instances.len < 2 or c.failed != null or c.summary[m].median <= 0) continue;
            try spread.print(arena, "{s}{s} {s} to {s}", .{ if (spread.items.len == 0) "" else "; ", sizeLabel(arena, c), metricValue(arena, m, @floatFromInt(c.summary[m].min)), metricValue(arena, m, @floatFromInt(c.summary[m].max)) });
        }
        if (spread.items.len > 0) try w.notes.append(arena, try std.fmt.allocPrint(arena, "{d} instances per case (cases that differ only in their seed); a case's figure is the median instance, and its spread is the instances': {s} {s}", .{ w.instances, headlineName(), spread.items }));
    }
    if (w.kind == .workload) try axisGrowths(arena, w);

    w.functions = try functionShares(arena, table, w, .cpu, sizes, sized);
    w.alloc_functions = try functionShares(arena, table, w, .alloc_bytes, sizes, sized);
    try findings(arena, table, w, sizes);
    try judgeCeiling(arena, w);
    try judgeSuperLinear(arena, w);
    sortFindings(arena, w);
}

const Profile = enum { cpu, alloc_bytes };

fn caseWeights(c: *const Case, p: Profile) []const [2]u64 {
    return if (p == .cpu) c.cpu else c.alloc_bytes;
}

/// What a case costs in the profile's terms: the headline median for CPU
/// samples, the median requested bytes for the allocation profile.
fn caseCost(c: *const Case, p: Profile) f64 {
    return if (p == .cpu) headline(c) else c.summary[4].median;
}

/// Inclusive share of each Roc function in each case's profile, the share in
/// the largest case, and (sized) the growth of share x case cost. Sorted by
/// the share in the largest case; at least 1% of it, at most 40.
fn functionShares(arena: std.mem.Allocator, table: *model.Table, w: *Workload, profile: Profile, sizes: []const f64, sized: bool) !std.ArrayList(FunctionRow) {
    const cases = w.cases;
    const frames = table.frames();
    const all_stacks = table.stacks();
    var index: std.HashMapUnmanaged(FnKey, usize, struct {
        pub fn hash(_: @This(), k: FnKey) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(k.name);
            h.update(&.{0});
            h.update(k.module);
            return h.final();
        }
        pub fn eql(_: @This(), x: FnKey, y: FnKey) bool {
            return std.mem.eql(u8, x.name, y.name) and std.mem.eql(u8, x.module, y.module);
        }
    }, 80) = .empty;
    var rows: std.ArrayList(FunctionRow) = .empty;
    var seen: std.ArrayList(usize) = .empty;
    var largest: ?usize = null;
    for (cases, 0..) |*c, ci| {
        const weights = caseWeights(c, profile);
        var total: u64 = 0;
        for (weights) |wt| total += wt[1];
        if (total == 0) continue;
        // The largest is the biggest size on the fit's slice.
        if (c.in_fit and (largest == null or (c.size orelse 0) >= (cases[largest.?].size orelse 0))) largest = ci;
        for (weights) |wt| {
            seen.clearRetainingCapacity();
            for (all_stacks[@intCast(wt[0])]) |fid| {
                const f = frames[fid];
                if (!isAnalysed(f.kind) or f.instrumentation or isHarness(f)) continue;
                const e = try index.getOrPut(arena, .{ .name = f.name, .module = f.module });
                if (!e.found_existing) {
                    e.value_ptr.* = rows.items.len;
                    const per_case = try arena.alloc(f64, cases.len);
                    @memset(per_case, 0);
                    try rows.append(arena, .{ .frame = fid, .name = f.name, .module = f.module, .kind = f.kind, .decl_line = table.declLine(f.name, f.module), .per_case = per_case, .share_largest = 0, .fit = null });
                    const added = &rows.items[rows.items.len - 1];
                    added.decl_inferred = added.decl_line == 0;
                    if (added.decl_line == 0 and !isLambda(f.name)) added.declared_in = table.declaredElsewhere(f.name, f.module);
                }
                const ri = e.value_ptr.*;
                // Without an out-of-line body there is no declaration line:
                // the lowest line seen in the function stands in for it.
                if (rows.items[ri].decl_inferred and f.line != 0 and (rows.items[ri].decl_line == 0 or f.line < rows.items[ri].decl_line)) rows.items[ri].decl_line = f.line;
                if (std.mem.indexOfScalar(usize, seen.items, ri) != null) continue;
                try seen.append(arena, ri);
                rows.items[ri].per_case[ci] += @floatFromInt(wt[1]);
            }
        }
        for (rows.items) |*r| r.per_case[ci] /= @floatFromInt(total);
    }
    if (profile == .cpu) w.largest = largest;
    // The debug info gives no declaration line for a function that exists
    // only inlined, and the one it gives is often a line of the body. With
    // the source, the line is the definition (`name = ...`) at or above it;
    // without, a line that is not the debug info's own is said to be near.
    for (rows.items) |*r| {
        if (r.decl_line == 0 or isLambda(r.name)) continue;
        const text = sourceText(r.module) orelse continue;
        const short = if (std.mem.lastIndexOfScalar(u8, r.name, '.')) |dot| r.name[dot + 1 ..] else r.name;
        if (agent.definitionLine(text, short, r.decl_line)) |line| {
            r.decl_line = line;
            r.decl_inferred = false;
            // The module's own source defines the name: the debug info's
            // other file is wrong, not the name.
            r.declared_in = "";
        }
    }
    const costs = try arena.alloc(f64, cases.len);
    const noise = try arena.alloc(f64, cases.len);
    for (rows.items) |*r| {
        r.share_largest = if (largest) |l| r.per_case[l] else 0;
        if (sized) {
            // A share of a handful of samples says nothing about growth: a
            // CPU fit needs 20 samples of the function in each case it counts.
            var supported: usize = 0;
            for (cases, 0..) |*c, i| {
                costs[i] = r.per_case[i] * caseCost(c, profile);
                noise[i] = if (profile == .cpu) shareNoise(r.per_case[i], c.cpu_total) else 0;
                if (profile != .cpu or r.per_case[i] * @as(f64, @floatFromInt(c.cpu_total)) >= 20) supported += 1;
            }
            r.fit = if (supported >= stats.min_sizes) stats.fitWithNoise(sizes, costs, noise) else null;
        }
    }
    std.mem.sort(FunctionRow, rows.items, {}, struct {
        fn less(_: void, a: FunctionRow, b: FunctionRow) bool {
            return a.share_largest > b.share_largest;
        }
    }.less);
    var kept: std.ArrayList(FunctionRow) = .empty;
    for (rows.items) |r| {
        if (kept.items.len == 40) break;
        if (r.share_largest < 0.01) continue;
        try kept.append(arena, r);
    }
    return kept;
}

/// The relative sampling error of a share `p` of `samples` CPU samples.
fn shareNoise(p: f64, samples: u64) f64 {
    if (p <= 0 or samples == 0) return 0;
    return @sqrt((1 - @min(p, 1)) / (p * @as(f64, @floatFromInt(samples))));
}

/// A function that is the whole of every case: the workload's own `run`
/// closure and the like. It carries any growth but explains none.
fn isWrapper(r: FunctionRow) bool {
    for (r.per_case) |share| if (share > 0 and share < 0.9) return false;
    return true;
}

/// The symbolizer names a lambda `Module:LINE#hash`.
fn isLambda(name: []const u8) bool {
    return std.mem.indexOfScalar(u8, name, '#') != null and std.mem.indexOfScalar(u8, name, ':') != null;
}

/// The sources found for the frames' modules, once symbolized.
var bench_sources: ?*const model.SourceMap = null;

fn sourceText(module: []const u8) ?[]const u8 {
    const map = bench_sources orelse return null;
    return if (map.get(module)) |s| s.text else null;
}

/// The line a lambda's name `Module:LINE#hash` (or `Module:~LINE#hash`)
/// gives, 0 when none.
fn lambdaLine(name: []const u8) u32 {
    const colon = std.mem.lastIndexOfScalar(u8, name, ':') orelse return 0;
    const hash_at = std.mem.indexOfScalarPos(u8, name, colon, '#') orelse return 0;
    const digits = std.mem.trimStart(u8, name[colon + 1 .. hash_at], "~");
    return std.fmt.parseInt(u32, digits, 10) catch 0;
}

/// A closure by where it is: "the closure in turned", "the `run` closure in
/// target", from the source when it was found.
fn closureWords(arena: std.mem.Allocator, module: []const u8, line: u32) ?[]const u8 {
    const text = sourceText(module) orelse return null;
    const def = agent.enclosingDefinition(text, line) orelse return null;
    const line_text = agent.sourceLine(text, line) orelse "";
    if (agent.closureField(line_text)) |field| return std.fmt.allocPrint(arena, "the `{s}` closure in {s}", .{ field, def }) catch null;
    return std.fmt.allocPrint(arena, "the closure in {s}", .{def}) catch null;
}

fn functionLabel(arena: std.mem.Allocator, r: FunctionRow) ![]const u8 {
    if (isLambda(r.name)) {
        const hash_at = std.mem.indexOfScalar(u8, r.name, '#').?;
        const where = r.name[0..hash_at];
        if (closureWords(arena, r.module, lambdaLine(r.name))) |words| return std.fmt.allocPrint(arena, "{s} ({s})", .{ words, where });
        return std.fmt.allocPrint(arena, "the closure at {s}", .{where});
    }
    if (r.module.len == 0) return r.name;
    if (r.declared_in.len != 0) return if (r.decl_line != 0)
        std.fmt.allocPrint(arena, "code at {s}:{d} named {s} (declared in {s}; merged or inlined here)", .{ r.module, r.decl_line, r.name, r.declared_in })
    else
        std.fmt.allocPrint(arena, "code in {s} named {s} (declared in {s}; merged or inlined here)", .{ r.module, r.name, r.declared_in });
    // Names of platform functions already carry their module.
    const qualified = std.mem.indexOfScalar(u8, r.name, '.') != null;
    if (r.decl_line != 0) return std.fmt.allocPrint(arena, "{s} ({s}:{s}{d})", .{ r.name, r.module, if (r.decl_inferred) "near " else "", r.decl_line });
    if (qualified) return r.name;
    return std.fmt.allocPrint(arena, "{s} ({s})", .{ r.name, r.module });
}

/// A number below 10 with the digits it needs: 3.00, 0.054, 0.00012.
fn smallNumber(arena: std.mem.Allocator, v: f64) []const u8 {
    const a = @abs(v);
    if (a == 0 or a >= 0.1) return std.fmt.allocPrint(arena, "{d:.2}", .{v}) catch "?";
    if (a >= 0.001) return std.fmt.allocPrint(arena, "{d:.4}", .{v}) catch "?";
    return std.fmt.allocPrint(arena, "{e:.2}", .{v}) catch "?";
}

/// "linear", "between linear and n log n", "n^1.42 (super-linear)".
fn shapeWords(arena: std.mem.Allocator, g: stats.Growth) ![]const u8 {
    var buf: [96]u8 = undefined;
    return arena.dupe(u8, g.label(&buf));
}

/// A number in a metric's unit, with decimals for small per-unit costs.
fn metricValue(arena: std.mem.Allocator, m: usize, v: f64) []const u8 {
    return switch (m) {
        0 => agent.fmtDuration(arena, v),
        4, 5, 6 => if (@abs(v) < 10) (std.fmt.allocPrint(arena, "{s} B", .{smallNumber(arena, v)}) catch "?") else agent.fmtBytes(arena, v),
        else => if (@abs(v) < 10) smallNumber(arena, v) else agent.fmtCount(arena, v),
    };
}

/// The shape with its parts: "linear: 10.5 M fixed + 510.0 k per unit of
/// size", "quadratic: 1.00 M fixed + 3.15 M growing at n=1024", "constant".
fn growthWords(arena: std.mem.Allocator, g: stats.Growth, m: usize) ![]const u8 {
    const shape = try shapeWords(arena, g);
    if (g.step_to > 0) return std.fmt.allocPrint(arena, "{s} (no shape fits: most of the change happens there; look for a limit or a change of method at that size)", .{shape});
    if (g.low == .constant or g.low == .irregular or g.low == .exponential or (g.low == .exponential_or_worse and g.power >= stats.max_power - 0.01)) return shape;
    const fixed = if (g.fixed_share >= 0.01) try std.fmt.allocPrint(arena, "{s} fixed + ", .{metricValue(arena, m, g.fixed)}) else "";
    // The parts given add up to the largest measurement; a fit that misses
    // it by more than 5% says so.
    const off = g.errorAtMax();
    const miss_fit = if (off > 0.05) try std.fmt.allocPrint(arena, " (the fitted shape is {d:.0}% off the measurement there)", .{off * 100}) else "";
    const bend = if (g.top_slope > 0) try std.fmt.allocPrint(arena, "; the growth changes at the top of the range: n^{d:.2} from n={d} to n={d}", .{ g.top_slope, g.top_from, g.max_size }) else "";
    const miss = try std.fmt.allocPrint(arena, "{s}{s}", .{ miss_fit, bend });
    if (g.shape == .linear and !g.free and off <= 0.05) return std.fmt.allocPrint(arena, "{s}: {s}{s} per unit of size", .{ shape, fixed, metricValue(arena, m, g.scale) });
    return std.fmt.allocPrint(arena, "{s}: {s}{s} growing at n={d}{s}", .{ shape, fixed, metricValue(arena, m, g.measuredGrowing()), g.max_size, miss });
}

/// What follows "grows": "as linear", "between linear and n log n", with
/// the parts in the metric's unit when `m` is given.
fn growPhrase(arena: std.mem.Allocator, g: stats.Growth, m: ?usize) ![]const u8 {
    const words = if (m) |metric| try growthWords(arena, g, metric) else try shapeWords(arena, g);
    if (g.step_to > 0) return std.fmt.allocPrint(arena, "with {s}", .{words});
    if (g.low != g.high) return words;
    return std.fmt.allocPrint(arena, "as {s}", .{words});
}

/// A function's growth after "grows".
fn exponentWords(arena: std.mem.Allocator, g: stats.Growth) ![]const u8 {
    return growPhrase(arena, g, null);
}

/// The index of the innermost frame of `stack` that is the function
/// (`name`, `module`), if any.
fn innermost(frames: []const model.FrameKey, stack: []const u32, name: []const u8, module: []const u8) ?usize {
    var i = stack.len;
    while (i > 0) {
        i -= 1;
        const f = frames[stack[i]];
        if (std.mem.eql(u8, f.name, name) and std.mem.eql(u8, f.module, module)) return i;
    }
    return null;
}

/// Whether `inner` is part of `outer` in a profile: every weighted stack
/// that reaches `inner` also reaches `outer`, and either `outer` has stacks
/// of its own or (each reaching every stack of the other) `inner` is the
/// deeper of the two.
fn within(table: *const model.Table, weights: []const [2]u64, inner: FunctionRow, outer: FunctionRow) bool {
    const frames = table.frames();
    const all = table.stacks();
    var seen = false;
    var deeper = false;
    var outer_alone = false;
    for (weights) |wt| {
        if (wt[1] == 0) continue;
        const st = all[@intCast(wt[0])];
        const i = innermost(frames, st, inner.name, inner.module);
        const o = innermost(frames, st, outer.name, outer.module);
        if (i) |ii| {
            const oo = o orelse return false;
            if (!seen) {
                seen = true;
                deeper = ii > oo;
            }
        } else if (o != null) outer_alone = true;
    }
    return seen and (outer_alone or deeper);
}

/// The line of `r` that carries most of its weight in a profile.
fn hotLine(table: *const model.Table, weights: []const [2]u64, r: FunctionRow) u32 {
    const frames = table.frames();
    const all = table.stacks();
    var lines: [16][2]u64 = undefined;
    var n: usize = 0;
    for (weights) |wt| {
        const st = all[@intCast(wt[0])];
        const at = innermost(frames, st, r.name, r.module) orelse continue;
        const line: u64 = frames[st[at]].line;
        if (line == 0) continue;
        var slot: ?usize = null;
        for (lines[0..n], 0..) |l, k| {
            if (l[0] == line) slot = k;
        }
        if (slot == null and n < lines.len) {
            lines[n] = .{ line, 0 };
            slot = n;
            n += 1;
        }
        if (slot) |k| lines[k][1] += wt[1];
    }
    var best: ?[2]u64 = null;
    for (lines[0..n]) |l| if (best == null or l[1] > best.?[1]) {
        best = l;
    };
    return if (best) |b| @intCast(b[0]) else r.decl_line;
}

/// The named app and builtin functions on the heaviest stack that reaches
/// `r`, outermost first, up to but not including `r`.
fn callPath(arena: std.mem.Allocator, table: *const model.Table, weights: []const [2]u64, r: FunctionRow) ![]const []const u8 {
    const frames = table.frames();
    const all = table.stacks();
    var heaviest: ?[2]u64 = null;
    for (weights) |wt| {
        if (innermost(frames, all[@intCast(wt[0])], r.name, r.module) == null) continue;
        if (heaviest == null or wt[1] > heaviest.?[1]) heaviest = wt;
    }
    const wt = heaviest orelse return &.{};
    const st = all[@intCast(wt[0])];
    const at = innermost(frames, st, r.name, r.module).?;
    var path: std.ArrayList([]const u8) = .empty;
    for (st[0..at]) |fid| {
        const f = frames[fid];
        // Closures have no name of their own (`Module:LINE#hash`,
        // `<roc-generated>#hash`): the path names the functions around them.
        if (!(f.kind == .roc or f.kind == .builtin) or f.instrumentation or isHarness(f) or std.mem.indexOfScalar(u8, f.name, '#') != null) continue;
        const name = if (std.mem.startsWith(u8, f.name, "Builtin.")) f.name["Builtin.".len..] else f.name;
        if (path.items.len > 0 and std.mem.eql(u8, path.items[path.items.len - 1], name)) continue;
        if (std.mem.eql(u8, f.name, r.name) and std.mem.eql(u8, f.module, r.module)) continue;
        try path.append(arena, name);
    }
    return agent.capPath(arena, try agent.collapseCycles(arena, path.items));
}

/// The functions that carry a cost's growth: the app functions (else the
/// builtins) that each account for at least 15% of the increase in cost
/// from the smallest to the largest case, leaving out any that holds
/// another of them, so the most specific remain; largest part first, at
/// most four. One that is the whole of every case (the workload's `run`
/// closure and the like) carries any growth but explains none, so it is
/// named only when nothing else qualifies.
fn blameSet(arena: std.mem.Allocator, table: *const model.Table, rows: []const FunctionRow, cases: []const Case, profile: Profile) ![]const Blamed {
    var first: ?usize = null;
    var last: ?usize = null;
    for (cases, 0..) |*c, i| {
        if (!c.in_fit or caseCost(c, profile) <= 0 or caseWeights(c, profile).len == 0) continue;
        if (first == null) first = i;
        last = i;
    }
    const a = first orelse return &.{};
    const b = last orelse return &.{};
    if (a == b) return &.{};
    const ca = caseCost(&cases[a], profile);
    const cb = caseCost(&cases[b], profile);
    const increase = cb - ca;
    if (increase <= 0) return &.{};
    const weights = caseWeights(&cases[b], profile);
    for ([_]bool{ false, true }) |wrappers| {
        for ([_]symbols.Kind{ .roc, .builtin }) |kind| {
            var picked: std.ArrayList(Blamed) = .empty;
            for (rows) |r| {
                if (r.kind != kind or isWrapper(r) != wrappers) continue;
                const part = (r.per_case[b] * cb - r.per_case[a] * ca) / increase;
                if (part < 0.15) continue;
                try picked.append(arena, .{ .row = r, .part = @min(part, 1), .line = 0, .path = &.{} });
            }
            if (picked.items.len == 0) continue;
            var kept: std.ArrayList(Blamed) = .empty;
            for (picked.items, 0..) |p, i| {
                const holds_another = for (picked.items, 0..) |q, j| {
                    if (i != j and within(table, weights, q.row, p.row)) break true;
                } else false;
                if (!holds_another) try kept.append(arena, p);
            }
            if (kept.items.len == 0) try kept.appendSlice(arena, picked.items);
            // The most specific functions may explain little of the growth
            // when it is spread over many callees of one function: then name
            // that caller too, the one held out that explains the most.
            if (explained(kept.items) < 0.5) {
                var caller: ?Blamed = null;
                for (picked.items) |p| {
                    const listed = for (kept.items) |k| {
                        if (std.mem.eql(u8, k.row.name, p.row.name) and std.mem.eql(u8, k.row.module, p.row.module)) break true;
                    } else false;
                    if (!listed and (caller == null or p.part > caller.?.part)) caller = p;
                }
                if (caller) |c| try kept.append(arena, c);
            }
            std.mem.sort(Blamed, kept.items, {}, struct {
                fn more(_: void, x: Blamed, y: Blamed) bool {
                    return x.part > y.part;
                }
            }.more);
            if (kept.items.len > 4) kept.shrinkRetainingCapacity(4);
            for (kept.items) |*k| {
                k.line = hotLine(table, weights, k.row);
                k.path = try callPath(arena, table, weights, k.row);
            }
            return kept.items;
        }
    }
    return &.{};
}

/// The growth of `metric`, unless its runs vary too much to settle one.
fn growthOf(w: *const Workload, metric: []const u8) ?stats.Growth {
    for (w.growth.items) |g| if (std.mem.eql(u8, g.metric, metric)) return if (g.unsettled()) null else g.fit;
    return null;
}

/// A growth line's words: the shape, or why none is given.
fn growthLine(arena: std.mem.Allocator, g: GrowthRow) []const u8 {
    if (g.spread > max_spread) return std.fmt.allocPrint(arena, "not classified: its runs vary by {d:.0}% (median over the cases), too much to tell a shape", .{g.spread * 100}) catch "not classified";
    if (g.unsettled()) return "not classified: the machine looked busy (see the warning)";
    return growthWords(arena, g.fit, metricIndex(g.metric)) catch "?";
}

/// How severe the growth of the headline cost is. A time is called too fast
/// only by the rule that can fail a program for it.
fn headlineSeverity(arena: std.mem.Allocator, w: *const Workload, g: stats.Growth) !Severity {
    const by_fit = severityOf(g);
    if (counters.available or by_fit == .info) return by_fit;
    for (w.axes.items) |*a| if (std.mem.eql(u8, a.name, w.axis)) {
        return if (try judgeAxis(arena, w, a, .{ .shape = .linear }) == .over) .major else .info;
    };
    return .info;
}

/// The power of the growing part, 0 for a constant cost.
fn powerOf(g: stats.Growth) f64 {
    return if (g.low == .constant) 0 else g.power;
}

fn severityOf(g: stats.Growth) Severity {
    if (!g.superLinear()) return .info;
    if (g.power_low >= 1.5 or @backingInt(g.low) >= @backingInt(stats.Class.quadratic)) return .major;
    return .minor;
}

/// The part of a growth the blamed functions explain together.
fn explained(blame: []const Blamed) f64 {
    var sum: f64 = 0;
    for (blame) |x| sum += x.part;
    return @min(sum, 1);
}

fn scoreOf(g: stats.Growth, blame: []const Blamed) f64 {
    if (!g.superLinear()) return 0;
    const part = if (blame.len == 0) 0.5 else explained(blame);
    return @max(g.power - 1, 0) * part;
}

/// "f (M:1) 50.0% and g (M:2) 49.0% of the largest case": the blamed
/// functions with their shares, and their growth when `with_growth`.
fn blameWords(arena: std.mem.Allocator, blame: []const Blamed, with_growth: bool) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (blame, 0..) |x, i| {
        if (i > 0) try text.appendSlice(arena, if (i + 1 == blame.len) " and " else ", ");
        try text.print(arena, "{s} {d:.1}%", .{ try functionLabel(arena, x.row), x.row.share_largest * 100 });
        if (with_growth) if (x.row.fit) |f| try text.print(arena, " (grows {s})", .{try exponentWords(arena, f)});
    }
    return text.items;
}

/// How complete the stacks of each case's profile are.
fn attribution(w: *const Workload, profile: Profile) Attribution {
    var a: Attribution = .{};
    for (w.cases, 0..) |*c, i| {
        if (c.failed != null) continue;
        const total: u64, const complete: u64 = switch (profile) {
            .cpu => .{ c.cpu_samples + c.unwind.dropped, @min(c.unwind.rooted, c.cpu_samples) },
            .alloc_bytes => .{ c.alloc_profile_allocs, c.alloc_profile_allocs -| c.alloc_incomplete },
        };
        if (total == 0) continue;
        a.profiled = true;
        const share = @as(f64, @floatFromInt(complete)) / @as(f64, @floatFromInt(total));
        if (a.worst_case == null or share < a.complete) {
            a.complete = share;
            a.worst_case = i;
        }
    }
    return a;
}

/// Appended to a finding whose shares come from incomplete stacks.
fn attributionWords(arena: std.mem.Allocator, w: *const Workload, a: Attribution, profile: Profile) ![]const u8 {
    const unit = if (profile == .cpu) "CPU samples" else "allocations";
    const at = if (a.worst_case) |i| w.cases[i].label else "?";
    if (a.withheld()) return std.fmt.allocPrint(arena, "; no function is named because only {d:.1}% of {s} ({s}) have a stack that reaches the entry point", .{ a.complete * 100, unit, at });
    return std.fmt.allocPrint(arena, "; shares are lower bounds: {d:.1}% of {s} ({s}) have a stack that reaches the entry point", .{ a.complete * 100, unit, at });
}

/// The cases on the fit's slice, with a size.
fn fitCases(w: *const Workload) usize {
    var n: usize = 0;
    for (w.cases) |c| n += @intFromBool(c.in_fit and c.size != null);
    return n;
}

fn findings(arena: std.mem.Allocator, table: *const model.Table, w: *Workload, sizes: []const f64) !void {
    const cases = w.cases;
    w.cpu_stacks = attribution(w, .cpu);
    w.alloc_stacks = attribution(w, .alloc_bytes);
    const cpu_stacks = w.cpu_stacks;
    if (w.largest == null) {
        // No profile to attribute with; the growth alone still says something.
        if (w.kind == .workload and fitCases(w) >= stats.min_sizes) if (growthOf(w, headlineName())) |total| {
            try w.ranked.append(arena, .{ .text = try std.fmt.allocPrint(arena, "{s} grow {s}", .{ headlineName(), try growPhrase(arena, total, metricIndex(headlineName())) }), .severity = try headlineSeverity(arena, w, total), .score = scoreOf(total, &.{}), .metric = headlineName(), .growth = total, .profile = .cpu, .blame = &.{} });
        };
        return rankFindings(arena, w);
    }
    if (w.kind == .scenario or fitCases(w) < stats.min_sizes) {
        // Where the cost goes: the most specific functions that matter.
        var listed: std.ArrayList(Blamed) = .empty;
        var text: std.ArrayList(u8) = .empty;
        const weights = caseWeights(&cases[w.largest.?], .cpu);
        if (!cpu_stacks.withheld()) for (w.functions.items) |r| {
            if (!(r.kind == .roc or r.kind == .builtin) or isWrapper(r)) continue;
            if (listed.items.len == 3) break;
            // A wrapper whose share is nearly that of a function it holds
            // says nothing more: name the inner one only.
            const wraps = for (w.functions.items) |q| {
                if (q.kind != .roc and q.kind != .builtin) continue;
                if (std.mem.eql(u8, q.name, r.name) and std.mem.eql(u8, q.module, r.module)) continue;
                if (r.share_largest - q.share_largest < 0.01 and r.share_largest >= q.share_largest and within(table, weights, q, r)) break true;
            } else false;
            if (wraps) continue;
            if (listed.items.len > 0) try text.appendSlice(arena, ", ");
            try text.print(arena, "{s} {d:.1}%", .{ try functionLabel(arena, r), r.share_largest * 100 });
            try listed.append(arena, .{ .row = r, .part = r.share_largest, .line = hotLine(table, weights, r), .path = try callPath(arena, table, weights, r) });
        };
        if (listed.items.len > 0 or cpu_stacks.withheld()) try w.ranked.append(arena, .{
            .text = if (cpu_stacks.withheld())
                try std.fmt.allocPrint(arena, "where the time goes is not known{s}", .{try attributionWords(arena, w, cpu_stacks, .cpu)})
            else
                try std.fmt.allocPrint(arena, "most of the time is in {s} (inclusive shares of CPU samples: a function's share includes what it calls, so shares of nested functions overlap){s}", .{ text.items, if (cpu_stacks.caveat()) try attributionWords(arena, w, cpu_stacks, .cpu) else "" }),
            .severity = .info,
            .score = 0,
            .metric = "",
            .growth = null,
            .profile = .cpu,
            .blame = listed.items,
        });
        return rankFindings(arena, w);
    }
    const total = growthOf(w, headlineName()) orelse return;
    const hm = metricIndex(headlineName());
    const severity = try headlineSeverity(arena, w, total);
    const flat = severity == .info;
    const blame: []const Blamed = if (cpu_stacks.withheld()) &.{} else try blameSet(arena, table, w.functions.items, cases, .cpu);
    var cpu: Finding = .{ .text = "", .severity = severity, .score = scoreOf(total, blame), .metric = headlineName(), .growth = total, .profile = .cpu, .blame = blame };
    const total_words = try growPhrase(arena, total, hm);
    if (total.low == .constant) {
        // Nothing grows, so nothing carries growth.
        cpu.text = try std.fmt.allocPrint(arena, "{s} are constant across the sizes", .{headlineName()});
        cpu.blame = &.{};
    } else if (flat and (blame.len == 0 or blame[0].row.fit == null or powerOf(blame[0].row.fit.?) < powerOf(total) + 0.15)) {
        if (blame.len > 0 and !isWrapper(blame[0].row)) {
            cpu.text = try std.fmt.allocPrint(arena, "{s} grow {s}, and no function grows faster; the largest part of the growth is in {s} ({d:.1}% of the largest case)", .{ headlineName(), total_words, try functionLabel(arena, blame[0].row), blame[0].row.share_largest * 100 });
            cpu.blame = blame[0..1];
        } else {
            cpu.text = try std.fmt.allocPrint(arena, "{s} grow {s}", .{ headlineName(), total_words });
            cpu.blame = &.{};
        }
    } else if (blame.len > 0) {
        const rest = try arena.alloc(f64, cases.len);
        for (cases, 0..) |*c, i| {
            var blamed_share: f64 = 0;
            for (blame) |x| blamed_share += x.row.per_case[i];
            rest[i] = if (c.failed != null or !c.in_fit) 0 else @max(1 - blamed_share, 0) * headline(c);
        }
        const rest_fit = stats.fit(sizes, rest);
        var line: std.ArrayList(u8) = .empty;
        if (blame.len == 1) {
            const p = blame[0].row;
            try line.print(arena, "{s} grow {s}; {s} grows {s} and is {d:.1}% of the largest case", .{ headlineName(), total_words, try functionLabel(arena, p), if (p.fit) |pf| try exponentWords(arena, pf) else "?", p.share_largest * 100 });
        } else {
            try line.print(arena, "{s} grow {s}, carried by {s} of the largest case", .{ headlineName(), total_words, try blameWords(arena, blame, true) });
        }
        if (rest_fit) |rf| try line.print(arena, "; everything else grows {s}", .{try exponentWords(arena, rf)});
        cpu.text = line.items;
    } else {
        cpu.text = try std.fmt.allocPrint(arena, "{s} grow {s}; no function carries a large part of the growth", .{ headlineName(), total_words });
    }
    if ((cpu.blame.len > 0 and cpu_stacks.caveat()) or (cpu_stacks.withheld() and total.low != .constant)) {
        cpu.text = try std.fmt.allocPrint(arena, "{s}{s}", .{ cpu.text, try attributionWords(arena, w, cpu_stacks, .cpu) });
    }
    if (flat and severityOf(total) != .info and total.step_to == 0) {
        cpu.text = try std.fmt.allocPrint(arena, "{s}; the measured times do not show that this is faster than linear", .{cpu.text});
    }
    if (total.step_to > 0) cpu.severity = .minor;
    try w.ranked.append(arena, cpu);
    if (growthOf(w, "alloc_bytes")) |bytes| if (bytes.step_to > 0 and total.step_to == 0) {
        try w.ranked.append(arena, .{ .text = try std.fmt.allocPrint(arena, "requested bytes grow {s}", .{try growPhrase(arena, bytes, 4)}), .severity = .minor, .score = 0, .metric = "alloc_bytes", .growth = bytes, .profile = .alloc_bytes, .blame = &.{} });
    };
    // Allocation traffic that grows faster than the work does.
    if (growthOf(w, "alloc_bytes")) |bytes| {
        if (bytes.superLinear() and bytes.power >= 1.3 and bytes.power >= powerOf(total) + 0.3) {
            const alloc_blame: []const Blamed = if (w.alloc_stacks.withheld()) &.{} else try blameSet(arena, table, w.alloc_functions.items, cases, .alloc_bytes);
            var line: std.ArrayList(u8) = .empty;
            try line.print(arena, "requested bytes grow {s}, faster than {s} ({s})", .{ try growPhrase(arena, bytes, 4), headlineName(), try shapeWords(arena, total) });
            if (alloc_blame.len == 1) {
                const p = alloc_blame[0].row;
                try line.print(arena, "; {s} requests {d:.1}% of them in the largest case", .{ try functionLabel(arena, p), p.share_largest * 100 });
                if (p.fit) |pf| try line.print(arena, " and grows {s}", .{try exponentWords(arena, pf)});
            } else if (alloc_blame.len > 1) {
                try line.print(arena, "; they are requested by {s} of the largest case", .{try blameWords(arena, alloc_blame, true)});
            }
            if (w.alloc_stacks.caveat()) try line.appendSlice(arena, try attributionWords(arena, w, w.alloc_stacks, .alloc_bytes));
            try w.ranked.append(arena, .{ .text = line.items, .severity = severityOf(bytes), .score = scoreOf(bytes, alloc_blame), .metric = "alloc_bytes", .growth = bytes, .profile = .alloc_bytes, .blame = alloc_blame });
        }
    }
    return rankFindings(arena, w);
}

/// Order a workload's findings by how much they explain, and list their texts.
/// An allocation site: the innermost function of the app (else a builtin)
/// on the allocating stacks, with what it requested in one run.
const Site = struct { name: []const u8, module: []const u8, line: u32, bytes: u64, count: u64 };

/// The table the waste findings read stacks from, set before the analysis.
var analysis_table: ?*const model.Table = null;

/// Whether a frame copies a list (or string) to make it unique before an
/// in-place update.
fn isUniquenessCopy(name: []const u8) bool {
    return std.mem.indexOf(u8, name, "makeUnique") != null or std.mem.indexOf(u8, name, "make_unique") != null;
}

/// The allocation sites of a case, largest first by bytes. With `copies`,
/// only allocations made to make a list unique, attributed to the function
/// that asked for the update.
fn allocSites(arena: std.mem.Allocator, table: *const model.Table, c: *const Case, copies: bool) ![]Site {
    const frames = table.frames();
    const stacks_ = table.stacks();
    var by_site: std.StringArrayHashMapUnmanaged(Site) = .empty;
    var counts: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    for (c.allocs) |wt| try counts.put(arena, wt[0], wt[1]);
    for (c.alloc_bytes) |wt| {
        const st = stacks_[@intCast(wt[0])];
        var end = st.len;
        if (copies) {
            var at: ?usize = null;
            for (st, 0..) |fid, i| if (isUniquenessCopy(frames[fid].name)) {
                at = i;
            };
            end = at orelse continue;
        }
        var site: ?model.FrameKey = null;
        var fallback: ?model.FrameKey = null;
        for (st[0..end]) |fid| {
            const f = frames[fid];
            if (f.instrumentation or isHarness(f) or f.line == 0) continue;
            if (f.kind == .roc) site = f;
            if (f.kind == .builtin and !isUniquenessCopy(f.name)) fallback = f;
        }
        const f = site orelse fallback orelse continue;
        const key = try std.fmt.allocPrint(arena, "{s}\x00{s}\x00{d}", .{ f.name, f.module, f.line });
        const e = try by_site.getOrPut(arena, key);
        if (!e.found_existing) e.value_ptr.* = .{ .name = f.name, .module = f.module, .line = f.line, .bytes = 0, .count = 0 };
        e.value_ptr.bytes += wt[1];
        e.value_ptr.count += counts.get(wt[0]) orelse 0;
    }
    const out = try arena.dupe(Site, by_site.values());
    std.mem.sort(Site, out, {}, struct {
        fn more(_: void, a: Site, b: Site) bool {
            return a.bytes > b.bytes;
        }
    }.more);
    return out;
}

/// "name at path:line: 8.0 MiB in 2 allocations".
fn siteWords(arena: std.mem.Allocator, s: Site) []const u8 {
    const name = if (isLambda(s.name)) (closureWords(arena, s.module, lambdaLine(s.name)) orelse "a closure") else s.name;
    return std.fmt.allocPrint(arena, "{s} at {s}: {s} in {d} allocation{s}", .{ name, location(arena, s.module, s.line), agent.fmtBytes(arena, @floatFromInt(s.bytes)), s.count, if (s.count == 1) "" else "s" }) catch "?";
}

/// Findings that do not depend on growth: at the largest measured case,
/// bytes copied to make lists unique, bytes moved by reallocation, and
/// bytes requested far beyond what is ever live. Each names the sites and
/// is ranked by the bytes it would save.
fn wasteFindings(arena: std.mem.Allocator, w: *Workload) !void {
    const table = analysis_table orelse return;
    var largest: ?*const Case = null;
    for (w.cases) |*c| if (c.failed == null and c.alloc_profile_allocs > 0) {
        largest = c;
    };
    const c = largest orelse return;
    const requested = c.summary[4].median;
    if (requested <= 0) return;
    const mib = 1024.0 * 1024.0;
    const where = sizeLabel(arena, c);

    // Uniqueness copies: a constant list (static data, such as a top-level
    // List.repeat) or one still shared elsewhere is copied whole by its
    // first in-place update.
    const copy_sites = try allocSites(arena, table, c, true);
    var copied: u64 = 0;
    for (copy_sites) |s| copied += s.bytes;
    if (copy_sites.len > 0 and @as(f64, @floatFromInt(copied)) >= @max(0.1 * requested, 64 * 1024)) {
        const s = copy_sites[0];
        const each = if (s.count > 0) s.bytes / s.count else s.bytes;
        try w.ranked.append(arena, .{
            .text = try std.fmt.allocPrint(arena, "{s} ({d:.0}% of requested bytes at {s}) are copies made to update a list in place that was shared or constant; most at {s} ({d} cop{s} of {s}): build the list inside the run (a top-level List.repeat is static data and is copied by its first update) or drop the other reference first", .{ agent.fmtBytes(arena, @floatFromInt(copied)), 100 * @as(f64, @floatFromInt(copied)) / requested, where, location(arena, s.module, s.line), s.count, if (s.count == 1) "y" else "ies", agent.fmtBytes(arena, @floatFromInt(each)) }),
            .severity = .minor,
            .score = 0.01 * @as(f64, @floatFromInt(copied)) / requested,
            .metric = "",
            .growth = null,
            .profile = .alloc_bytes,
            .blame = &.{},
            .sites = copy_sites[0..@min(copy_sites.len, 3)],
        });
    }
    const sites = try allocSites(arena, table, c, false);
    const top = sites[0..@min(sites.len, 3)];
    // Reallocation that moves bytes: capacity lost, growth by appending.
    const moved = c.summary[6].median;
    if (moved >= @max(0.25 * requested, mib)) try w.ranked.append(arena, .{
        .text = try std.fmt.allocPrint(arena, "{s} moved by reallocation at {s} ({d:.0}% of the {s} requested): a list or string grows by repeated reallocation, or loses its capacity (for example `List.with_capacity(n).concat(...)`); give it its final capacity once", .{ agent.fmtBytes(arena, moved), where, 100 * moved / requested, agent.fmtBytes(arena, requested) }),
        .severity = .minor,
        .score = 0.01 * moved / requested,
        .metric = "",
        .growth = null,
        .profile = .alloc_bytes,
        .blame = &.{},
        .sites = top,
    });
    // Requests far above what is ever live: building and dropping.
    const peak_live = c.summary[5].median;
    if (requested >= mib and peak_live > 0 and requested >= 4 * peak_live) try w.ranked.append(arena, .{
        .text = try std.fmt.allocPrint(arena, "{s} requested at {s}, {d:.1} times the peak live {s}: most allocations are built and dropped within the run", .{ agent.fmtBytes(arena, requested), where, requested / peak_live, agent.fmtBytes(arena, peak_live) }),
        .severity = .info,
        .score = 0.001 * (1 - peak_live / requested),
        .metric = "",
        .growth = null,
        .profile = .alloc_bytes,
        .blame = &.{},
        .sites = top,
    });
    w.top_sites = top;
    w.top_sites_at = where;
}

fn rankFindings(arena: std.mem.Allocator, w: *Workload) !void {
    try wasteFindings(arena, w);
    sortFindings(arena, w);
}

fn sortFindings(arena: std.mem.Allocator, w: *Workload) void {
    std.mem.sort(Finding, w.ranked.items, {}, struct {
        fn more(_: void, x: Finding, y: Finding) bool {
            return x.score > y.score;
        }
    }.more);
    w.findings.clearRetainingCapacity();
    for (w.ranked.items) |f| w.findings.append(arena, f.text) catch {};
}

// ---------------------------------------------------------------------------
// Output

fn human(buf: []u8, v: f64) []const u8 {
    const a = @abs(v);
    if (a >= 1e9) return std.fmt.bufPrint(buf, "{d:.2} G", .{v / 1e9}) catch "?";
    if (a >= 1e6) return std.fmt.bufPrint(buf, "{d:.2} M", .{v / 1e6}) catch "?";
    if (a >= 1e4) return std.fmt.bufPrint(buf, "{d:.1} k", .{v / 1e3}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.0}", .{v}) catch "?";
}

/// The clock's resolution: macOS's uptime clock ticks at 24 MHz.
var clock_tick_ns: f64 = 1;

fn humanNs(buf: []u8, ns: f64) []const u8 {
    if (ns < clock_tick_ns) return std.fmt.bufPrint(buf, "<{d:.0} ns", .{clock_tick_ns}) catch "?";
    if (ns >= 1e9) return std.fmt.bufPrint(buf, "{d:.2} s", .{ns / 1e9}) catch "?";
    if (ns >= 1e6) return std.fmt.bufPrint(buf, "{d:.2} ms", .{ns / 1e6}) catch "?";
    if (ns >= 1e3) return std.fmt.bufPrint(buf, "{d:.2} us", .{ns / 1e3}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.0} ns", .{ns}) catch "?";
}

fn humanBytes(buf: []u8, b: f64) []const u8 {
    if (b >= 1 << 30) return std.fmt.bufPrint(buf, "{d:.1} GiB", .{b / (1 << 30)}) catch "?";
    if (b >= 1 << 20) return std.fmt.bufPrint(buf, "{d:.1} MiB", .{b / (1 << 20)}) catch "?";
    if (b >= 1 << 10) return std.fmt.bufPrint(buf, "{d:.1} KiB", .{b / (1 << 10)}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.0} B", .{b}) catch "?";
}

fn pct(s: stats.Summary) f64 {
    return if (s.median > 0) 100 * s.mad / s.median else 0;
}

const Out = struct {
    buf: std.ArrayList(u8) = .empty,
    arena: std.mem.Allocator,
    fn p(self: *Out, comptime fmt: []const u8, args: anytype) void {
        self.buf.print(self.arena, fmt, args) catch {};
    }
};

/// How complete the CPU profile's stacks are, and how many samples the
/// sampler delivered: printed for every workload with a CPU profile.
fn stacksWords(arena: std.mem.Allocator, w: *const Workload) ?[]const u8 {
    var samples: u64 = 0;
    var rooted: u64 = 0;
    var dropped: u64 = 0;
    var elided: u64 = 0;
    var too_deep: u64 = 0;
    var signals: u64 = 0;
    var ticks: u64 = 0;
    var wall: u64 = 0;
    var handler_ns: u64 = 0;
    var interval_us: u64 = 0;
    for (w.cases) |*c| {
        if (c.failed != null or c.cpu_runs == 0) continue;
        samples += c.cpu_samples;
        rooted += @min(c.unwind.rooted, c.cpu_samples);
        dropped += c.unwind.dropped;
        elided += c.unwind.elided;
        too_deep += c.unwind.too_deep;
        signals += c.unwind.signals;
        ticks += c.unwind.ticks;
        wall += c.cpu_wall_ns;
        handler_ns += c.unwind.handler_ns;
        interval_us = c.interval_us;
    }
    if (samples == 0 and dropped == 0) return null;
    var text: std.ArrayList(u8) = .empty;
    // A dropped sample is one whose stack was not kept: it counts against
    // completeness like a stack that stopped short.
    const taken = samples + dropped;
    const share = if (taken == 0) 0 else @as(f64, @floatFromInt(rooted)) / @as(f64, @floatFromInt(taken));
    text.print(arena, "{d:.1}% of {d} CPU samples reach the entry point", .{ share * 100, taken }) catch return null;
    const a = w.cpu_stacks;
    if (a.worst_case) |i| if (a.complete < share - 0.0005) text.print(arena, " (fewest at {s}: {d:.1}%)", .{ w.cases[i].label, a.complete * 100 }) catch {};
    text.print(arena, "; {d} dropped{s}, {d} deeper than {d} frames (middle left out)", .{ dropped, if (dropped > 0) " with the sample buffer full" else "", elided, sampler.max_frames }) catch {};
    if (too_deep > 0) text.print(arena, "; {d} deeper than {d} frames, where the walk stops (not counted as reaching the entry point)", .{ too_deep, unwind.max_walk }) catch {};
    if (wall > 0 and interval_us > 0) {
        const rate = @as(f64, @floatFromInt(signals)) * 1e9 / @as(f64, @floatFromInt(wall));
        const sent = @as(f64, @floatFromInt(ticks)) * 1e9 / @as(f64, @floatFromInt(wall));
        text.print(arena, "; {d:.1} kHz delivered of {d:.1} kHz requested ({d:.1} kHz sent)", .{ rate / 1e3, 1e3 / @as(f64, @floatFromInt(interval_us)), sent / 1e3 }) catch {};
    }
    if (signals > 0) text.print(arena, ", {d:.1} us per sample in the handler", .{@as(f64, @floatFromInt(handler_ns)) / 1e3 / @as(f64, @floatFromInt(signals))}) catch {};
    if (a.withheld()) {
        text.appendSlice(arena, "; too few to name functions") catch {};
    } else if (a.caveat()) text.appendSlice(arena, "; function shares are lower bounds") catch {};
    return text.items;
}

fn printWorkload(out: *Out, table: *const model.Table, w: *const Workload) void {
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    var b4: [32]u8 = undefined;
    var b5: [32]u8 = undefined;
    out.p("\n{s}  ({s}, {d} case{s}{s})\n", .{ w.name, @tagName(w.kind), w.cases.len, if (w.cases.len == 1) "" else "s", workloadWords(out.arena, w) });
    // The case column fits the longest label.
    var width: usize = 12;
    for (w.cases) |*c| width = @max(width, caseColumnText(out.arena, w, c).len);
    if (w.cases.len > 0) out.p("  {s} {s:>7}  {s:>20}  {s:>20}  {s:>8}  {s:>10}  {s:>10}\n", .{ padTo(out.arena, "case", width), "runs", "instructions ±MAD", "time ±MAD", "allocs", "bytes", "peak live" });
    for (w.cases) |c| {
        const s = c.summary;
        const ins = if (!counters.available) "n/a" else if (c.runs < 2) (std.fmt.bufPrint(&b5, "{s} (1 run)", .{human(&b1, s[1].median)}) catch "?") else std.fmt.bufPrint(&b5, "{s} ±{d:.1}%", .{ human(&b1, s[1].median), pct(s[1]) }) catch "?";
        var tb: [40]u8 = undefined;
        const tm = if (s[0].median < 4 * clock_tick_ns and s[0].mean > 0) (std.fmt.bufPrint(&tb, "~{d:.0} ns mean", .{s[0].mean}) catch "?") else (std.fmt.bufPrint(&tb, "{s} ±{d:.1}%", .{ humanNs(&b2, s[0].median), pct(s[0]) }) catch "?");
        _ = &b3;
        const label = caseColumnText(out.arena, w, &c);
        if (c.failed) |message| {
            out.p("  {s} {s}: {s}\n", .{ padTo(out.arena, label, width), failedWord(&c), message });
            continue;
        }
        var ab: [32]u8 = undefined;
        const shown_ins = if (c.at_floor) "~0 (floor)" else ins;
        out.p("  {s} {d:>7}  {s:>20}  {s:>20}  {s:>8}  {s:>10}  {s:>10}\n", .{ padTo(out.arena, label, width), c.runs, shown_ins, tm, human(&ab, s[3].median), humanBytes(&b4, s[4].median), humanBytes(&b1, s[5].median) });
        if (c.instances.len > 1 and counters.available) out.p("  {s} {d} instances: instructions {s} to {s}\n", .{ padTo(out.arena, "", width), c.instances.len, human(&b1, @floatFromInt(s[1].min)), human(&b2, @floatFromInt(s[1].max)) });
    }
    if (w.growth.items.len > 0) {
        out.p("  growth (fixed cost + the part that grows with size):\n", .{});
        for (w.growth.items) |g| {
            if (std.mem.eql(u8, g.metric, "cycles") or std.mem.eql(u8, g.metric, "realloc_moved_bytes")) continue;
            out.p("    {s:<16} {s}\n", .{ metricWords(g.metric), growthLine(out.arena, g) });
        }
    }
    for (w.axes.items) |a| {
        if (std.mem.eql(u8, a.name, w.axis) and w.axes.items.len == 1) continue;
        out.p("    {s:<16} {s}\n", .{ axisTitle(out.arena, a), if (a.fit) |f| (growthWords(out.arena, f, metricIndex(headlineName())) catch "?") else a.reason });
    }
    if (w.plan.max_growth) |c| out.p("  max_growth {s}: {s}\n", .{ c.words(out.arena), ceilingWords(out.arena, w) });
    if (w.sentinel_drift) |drift| {
        out.p("  sentinel drift: {s}{s}\n", .{ fmtDriftPct(out.arena, drift), if (@abs(drift) > 0.05) " (machine speed drifted over the run)" else "" });
    }
    for (w.findings.items) |f| out.p("  finding: {s}\n", .{f});
    for (w.notes.items) |n| out.p("  note: {s}\n", .{n});
    if (w.top_sites.len > 0) {
        out.p("  allocation sites (at {s}):", .{w.top_sites_at});
        for (w.top_sites, 0..) |site, i| out.p("{s} {s}", .{ if (i == 0) "" else ";", siteWords(out.arena, site) });
        out.p("\n", .{});
    }
    if (stacksWords(out.arena, w)) |words| out.p("  stacks: {s}\n", .{words});
    // Self time in the largest case: where the cycles go.
    var largest: ?*const Case = null;
    for (w.cases) |*c| if (c.cpu_total > 0) {
        largest = c;
    };
    if (largest) |c| if (c.cpu_total < min_shown_samples) {
        out.p("  self time ({s}): {d} samples are too few to show\n", .{ c.label, c.cpu_total });
    } else {
        const pairs = selfTime(out.arena, table, c);
        out.p("  self time ({s}, {d} samples):", .{ c.label, c.cpu_total });
        for (pairs[0..@min(4, pairs.len)], 0..) |pr, i| {
            out.p("{s} {s} {d:.1}%", .{ if (i == 0) "" else ",", pr.name, 100 * @as(f64, @floatFromInt(pr.w)) / @as(f64, @floatFromInt(c.cpu_total)) });
        }
        out.p("\n", .{});
    };
}

/// "; fitted against bytes (from the input), 8 instances per case".
fn workloadWords(arena: std.mem.Allocator, w: *const Workload) []const u8 {
    var text: std.ArrayList(u8) = .empty;
    if (w.kind == .workload) {
        switch (w.plan.measure) {
            .case => if (!std.mem.eql(u8, w.axis, "size")) text.print(arena, "; n is {s}", .{w.axis}) catch {},
            .input => text.print(arena, "; n is {s}, read from the input", .{w.axis}) catch {},
            .output => text.print(arena, "; n is {s}, read from the result", .{w.axis}) catch {},
        }
        if (w.instances > 1) text.print(arena, "; {d} instances per case", .{w.instances}) catch {};
    }
    return text.items;
}

fn padTo(arena: std.mem.Allocator, text: []const u8, width: usize) []const u8 {
    if (text.len >= width) return text;
    const out = arena.alloc(u8, width) catch return text;
    @memcpy(out[0..text.len], text);
    @memset(out[text.len..], ' ');
    return out;
}

/// What the case column shows: the size alone for a case that is a size.
fn caseColumnText(arena: std.mem.Allocator, w: *const Workload, c: *const Case) []const u8 {
    if (c.size != null and w.plan.measure == .case and c.params.len == 1) return std.fmt.allocPrint(arena, "{d}", .{c.size.?}) catch "?";
    return caseColumn(arena, w, c);
}

/// The case column: its label, with the fit axis's value when that comes
/// from `measure`.
fn caseColumn(arena: std.mem.Allocator, w: *const Workload, c: *const Case) []const u8 {
    if (w.plan.measure != .case) if (c.size) |n| return std.fmt.allocPrint(arena, "{s} ({s} {d})", .{ c.label, w.axis, n }) catch c.label;
    return c.label;
}

fn axisTitle(arena: std.mem.Allocator, a: AxisGrowth) []const u8 {
    if (a.at.len > 0) return std.fmt.allocPrint(arena, "against {s} at {s}", .{ a.name, a.at }) catch a.name;
    return std.fmt.allocPrint(arena, "against {s}", .{a.name}) catch a.name;
}

fn ceilingWords(arena: std.mem.Allocator, w: *const Workload) []const u8 {
    if (w.ceiling.over) {
        const g = w.ceiling.growth.?;
        return std.fmt.allocPrint(arena, "OVER: {s} grow {s} against {s}", .{ judgedName(), growPhrase(arena, g, null) catch "?", w.ceiling.axis }) catch "OVER";
    }
    return w.ceiling.note;
}

const SelfPair = struct { name: []const u8, w: u64 };

/// Self time in a case's CPU profile by leaf function name, largest first.
/// Host frames by what they are: the platform allocator (`allocator:
/// c_malloc.aligned_alloc_inner`) and the platform's own measurement code
/// (one entry, `roc-star measurement`).
fn hostLabel(arena: std.mem.Allocator, name: []const u8) []const u8 {
    const allocator_names = [_][]const u8{ "roc_alloc", "roc_dealloc", "roc_realloc", "malloc", "free", "realloc", "posix_memalign", "aligned_alloc", "_malloc_zone_malloc", "_free" };
    for (allocator_names) |n| if (std.mem.eql(u8, name, n)) return std.fmt.allocPrint(arena, "allocator: {s}", .{name}) catch name;
    if (std.mem.startsWith(u8, name, "c_malloc.") or std.mem.startsWith(u8, name, "main.large_blocks") or std.mem.startsWith(u8, name, "main.allocImpl") or std.mem.startsWith(u8, name, "main.deallocImpl")) return std.fmt.allocPrint(arena, "allocator: {s}", .{name}) catch name;
    if (std.mem.startsWith(u8, name, "perf.") or std.mem.startsWith(u8, name, "main.hostScope") or std.mem.startsWith(u8, name, "observation.")) return "roc-star measurement";
    return name;
}

fn selfTime(arena: std.mem.Allocator, table: *const model.Table, c: *const Case) []const SelfPair {
    const frames = table.frames();
    const stacks_ = table.stacks();
    var self: std.StringArrayHashMapUnmanaged(u64) = .empty;
    for (c.cpu) |wt| {
        const st = stacks_[@intCast(wt[0])];
        if (st.len == 0) continue;
        const e = self.getOrPut(arena, hostLabel(arena, frames[st[st.len - 1]].name)) catch continue;
        if (!e.found_existing) e.value_ptr.* = 0;
        e.value_ptr.* += wt[1];
    }
    var pairs: std.ArrayList(SelfPair) = .empty;
    for (self.keys(), self.values()) |k, v| pairs.append(arena, .{ .name = k, .w = v }) catch {};
    std.mem.sort(SelfPair, pairs.items, {}, struct {
        fn less(_: void, a: SelfPair, b: SelfPair) bool {
            return a.w > b.w;
        }
    }.less);
    return pairs.items;
}

fn writeSummary(j: *std.json.Stringify, s: stats.Summary, values: []const u64) !void {
    try j.beginObject();
    inline for (.{ "min", "median", "mean", "max", "stddev", "mad", "outliers" }) |name| {
        try j.objectField(name);
        try j.write(@field(s, name));
    }
    try j.objectField("values");
    try j.beginArray();
    const cap: usize = 2000;
    if (values.len <= cap) {
        for (values) |v| try j.write(v);
    } else {
        for (0..cap) |i| try j.write(values[i * values.len / cap]);
    }
    try j.endArray();
    try j.endObject();
}

fn writeProfile(j: *std.json.Stringify, unit: []const u8, interval_ns: ?u64, weights: []const [2]u64) !void {
    var total: u64 = 0;
    for (weights) |wt| total += wt[1];
    try j.beginObject();
    try j.objectField("unit");
    try j.write(unit);
    if (interval_ns) |i| {
        try j.objectField("interval_ns");
        try j.write(i);
    }
    try j.objectField("total");
    try j.write(total);
    try j.objectField("weights");
    try j.write(weights);
    try j.endObject();
}

fn writeGrowth(j: *std.json.Stringify, g: stats.Growth) !void {
    try j.objectField("exponent");
    try j.write(g.exponent);
    try j.objectField("r2");
    try j.write(g.r2);
    try j.objectField("class");
    var buf: [96]u8 = undefined;
    try j.write(g.label(&buf));
    // The fixed cost and the growing part `scale * shape(n)`.
    try j.objectField("fixed");
    try j.write(g.fixed);
    try j.objectField("scale");
    try j.write(g.scale);
    try j.objectField("shape");
    try j.write(g.shape.words());
    try j.objectField("class_low");
    try j.write(g.low.words());
    try j.objectField("class_high");
    try j.write(g.high.words());
    try j.objectField("power");
    try j.write(g.power);
    try j.objectField("power_low");
    try j.write(g.power_low);
    try j.objectField("power_high");
    try j.write(g.power_high);
    try j.objectField("fixed_share");
    try j.write(g.fixed_share);
    try j.objectField("points");
    try j.write(g.points);
    try j.objectField("misfit");
    try j.write(g.misfit);
    if (g.step_to > 0) {
        try j.objectField("step_from");
        try j.write(g.step_from);
        try j.objectField("step_to");
        try j.write(g.step_to);
    }
}

/// A case's parameters (or reported sizes) as an object: numbers as
/// numbers, the rest as their text.
fn writeParams(arena: std.mem.Allocator, j: *std.json.Stringify, params: []const cases_mod.Param) !void {
    try j.beginObject();
    for (params) |p| {
        try j.objectField(p.name);
        switch (p.value) {
            .int => |i| try j.write(i.value),
            .float => |f| try j.write(f),
            .boolean => |b| try j.write(b),
            .text, .tag, .other => |t| {
                _ = arena;
                try j.write(t);
            },
        }
    }
    try j.endObject();
}

fn writeFunctions(j: *std.json.Stringify, rows: []const FunctionRow) !void {
    try j.beginArray();
    for (rows) |r| {
        try j.beginObject();
        try j.objectField("frame");
        try j.write(r.frame);
        try j.objectField("name");
        try j.write(r.name);
        try j.objectField("module");
        try j.write(r.module);
        try j.objectField("decl_line");
        try j.write(r.decl_line);
        if (r.decl_inferred) {
            try j.objectField("decl_line_inferred");
            try j.write(true);
        }
        if (r.declared_in.len != 0) {
            try j.objectField("declared_in");
            try j.write(r.declared_in);
        }
        try j.objectField("share_largest");
        try j.write(r.share_largest);
        if (r.fit) |f| try writeGrowth(j, f);
        try j.objectField("per_case");
        try j.write(r.per_case);
        try j.endObject();
    }
    try j.endArray();
}

/// Where a case failed; for a case of instances, where its first failed one did.
fn failedStage(c: *const Case) ?[]const u8 {
    for (c.instances) |*instance| if (failedStage(instance)) |stage| return stage;
    const reason = c.failed orelse return null;
    if (std.mem.startsWith(u8, reason, "in setup:")) return "setup";
    return if (std.mem.startsWith(u8, reason, "in run:")) "run" else "worker";
}

/// Emit each isolated case before analysis so earlier cases stay visible
/// if the worker is interrupted. Three arrays share the same run index.
fn emitSuiteCase(w: *const Workload, c: *Case, index: usize) !void {
    const gpa = std.heap.c_allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try j.beginObject();
    const metadata = .{
        .case_index = index,
        .label = c.label,
        .size_value = c.sweep orelse c.size,
        .x_value = c.size,
        .axis_name = w.axis,
        .axis_source = @tagName(w.plan.measure),
        .in_fit = c.in_fit and c.seed == null,
        .is_sentinel = c.is_sentinel,
        .at_floor = counters.available and c.runs != 0 and c.summary[1].median <= floorTolerance(),
        .single_run = c.runs == 1,
        .wall_capped = c.wall_capped or c.cpu_wall_capped,
        .seed = c.seed,
        .runs = c.runs,
        .warmup_runs = c.warmup_runs,
        .wall_ns = c.wall_ns,
        .cpu_ns = if (c.cpu_ns > 0) c.cpu_ns else null,
        .cpu_ns_error = if (c.cpu_ns > 0) c.cpu_error else null,
        .cpu_rounds = if (c.cpu_ns > 0 and c.rounds.len > 0) c.rounds.len else null,
        .cpu_runs = c.cpu_runs,
        .cpu_wall_ns = c.cpu_wall_ns,
        .start_offset_ms = c.start_offset_ms,
        .minor_page_faults = c.minor_page_faults,
        .major_page_faults = c.major_page_faults,
        .failed_stage = failedStage(c),
        .failed_reason = c.failed,
        .unwind_mode = c.unwind.mode,
        .unwind_samples = c.cpu_samples,
        .unwind_rooted = c.unwind.rooted,
        .unwind_incomplete = c.unwind.incomplete,
        .unwind_dropped = c.unwind.dropped,
        .unwind_elided = c.unwind.elided,
        .unwind_too_deep = c.unwind.too_deep,
        .unwind_signals = c.unwind.signals,
        .unwind_ticks = c.unwind.ticks,
        .unwind_rule_misses = c.unwind.rule_misses,
        .unwind_read_failures = c.unwind.read_failures,
    };
    inline for (comptime std.meta.fieldNames(@TypeOf(metadata))) |field| {
        try j.objectField(field);
        try j.write(@field(metadata, field));
    }
    try j.objectField("params");
    try writeParams(a, &j, c.params);
    if (c.size_bytes.len != 0) {
        const bare: []const u8 = if (w.plan.measure == .output) "output size" else "input size";
        const sizes = try cases_mod.decode(a, c.size_bytes, bare);
        try j.objectField("sizes");
        try writeParams(a, &j, sizes);
    }
    try j.objectField("metrics");
    try j.beginObject();
    for (metric_names, c.values, 0..) |name, raw, m| {
        if ((m == 1 or m == 2) and !counters.available) continue;
        var count = raw.len;
        if (c.instances.len > 0) {
            count = 0;
            for (c.instances) |instance| count += @intFromBool(instance.failed == null);
        }
        const samples = try a.alloc(f64, count);
        if (c.instances.len == 0) {
            for (samples, raw) |*out_sample, value| out_sample.* = @floatFromInt(value);
        } else {
            var populated: usize = 0;
            for (c.instances) |instance| {
                if (instance.failed != null) continue;
                samples[populated] = instance.summary[m].median;
                populated += 1;
            }
        }
        c.suite_summary[m] = try stats.suiteSummary(gpa, samples);
        if (c.suite_summary[m]) |summary| {
            try j.objectField(name);
            try j.write(summary);
        }
    }
    try j.endObject();
    if (c.instances.len == 0) for (metric_names[0..3], c.values[0..3], 0..) |name, samples, m| {
        if (m != 0 and !counters.available) continue;
        try j.objectField(name);
        try j.write(samples);
    };
    try j.endObject();
    suite_wire.emitRaw(.bench_case, out.written());
}

fn worstSentinelDrift(workloads: []const Workload) ?f64 {
    var worst: ?f64 = null;
    for (workloads) |w| {
        const drift = w.sentinel_drift orelse continue;
        if (worst == null or @abs(drift) > @abs(worst.?)) worst = drift;
    }
    return worst;
}

fn fmtDriftPct(arena: std.mem.Allocator, drift: f64) []const u8 {
    const pct_val = drift * 100;
    const sign: []const u8 = if (pct_val > 0) "+" else "";
    return std.fmt.allocPrint(arena, "{s}{d:.1}%", .{ sign, pct_val }) catch "?";
}

/// The report as JSON of at most `limit` bytes. Stacks that differ at every
/// allocation can take far more than the rest of the report, so the largest
/// profiles are left out, with a note, until the rest fits. The shares and
/// growth of functions came from the whole profile and stay.
fn jsonWithin(arena: std.mem.Allocator, table: *model.Table, workloads: []const Workload, o: *const Options, notes: []const []const u8, limit: usize) ![]u8 {
    while (true) {
        const json = try buildJson(arena, table, workloads, o, notes);
        if (json.len <= limit or !try leaveOutProfiles(arena, table, workloads, json.len, limit)) return json;
    }
}

/// Leave out the largest profiles of a report of `length` bytes, until the
/// stacks that only they use make up the excess. False when none is left.
fn leaveOutProfiles(arena: std.mem.Allocator, table: *model.Table, workloads: []const Workload, length: usize, limit: usize) !bool {
    const Large = struct { case: *Case, what: Pass, stacks: []const [2]u64, bytes: usize };
    const sizes = try arena.alloc(usize, table.stacks().len);
    for (table.stacks(), sizes) |stack, *size| {
        size.* = 0;
        for (stack) |frame| size.* += std.fmt.count("{d},", .{frame});
    }
    const uses = try arena.alloc(u32, sizes.len);
    @memset(uses, 0);
    var profiles: std.ArrayList(Large) = .empty;
    for (workloads) |w| for (w.cases) |*c| for ([_]Pass{ .cpu, .allocs }) |what| {
        const stacks = if (what == .cpu) c.cpu else c.allocs;
        if (stacks.len == 0) continue;
        var bytes: usize = 0;
        for (stacks) |weight| {
            uses[@intCast(weight[0])] += 1;
            bytes += sizes[@intCast(weight[0])];
        }
        try profiles.append(arena, .{ .case = c, .what = what, .stacks = stacks, .bytes = bytes });
    };
    std.mem.sort(Large, profiles.items, {}, struct {
        fn larger(_: void, x: Large, y: Large) bool {
            return x.bytes > y.bytes;
        }
    }.larger);
    var left = length;
    for (profiles.items) |p| {
        if (left <= limit) break;
        for (p.stacks) |weight| {
            const stack: usize = @intCast(weight[0]);
            uses[stack] -= 1;
            if (uses[stack] > 0) continue;
            table.leaveOut(stack);
            left -|= sizes[stack];
        }
        const why = try std.fmt.allocPrint(arena, "takes {s} of a report of {s}, which may hold {s}", .{ agent.fmtBytes(arena, @floatFromInt(p.bytes)), agent.fmtBytes(arena, @floatFromInt(length)), agent.fmtBytes(arena, @floatFromInt(limit)) });
        try missProfile(arena, p.case, p.what, why);
        if (p.what == .cpu) p.case.cpu = &.{} else {
            p.case.allocs = &.{};
            p.case.alloc_bytes = &.{};
            p.case.alloc_sites = &.{};
        }
    }
    return profiles.items.len > 0;
}

fn buildJson(arena: std.mem.Allocator, table: *model.Table, workloads: []const Workload, o: *const Options, notes: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try j.beginObject();
    try j.objectField("schema");
    try j.write(schema);
    try j.objectField("executable");
    try j.write(session.executable);
    try j.objectField("debug_info");
    try j.write(table.debug_info);
    try j.objectField("instrumented");
    try j.write(session.instrumented);
    try j.objectField("build");
    try j.write(Build.current());
    try j.objectField("headline");
    try j.write(headlineName());
    try j.objectField("validity");
    try j.write(.{
        .machine_busy = busy != null,
        .busy_reasons_json = busy_measurements,
        .sentinel_drift = worstSentinelDrift(workloads),
    });
    // The empty region's cost, subtracted from every run's instructions and
    // cycles (time is not corrected).
    try j.objectField("floor");
    try j.write(.{ .instructions = floor.instructions, .cycles = floor.cycles, .ns = floor.ns, .instructions_mad = floor.instructions_mad, .runs = floor.runs, .tolerance = floorTolerance() });
    try j.objectField("settings");
    try j.write(.{ .min_runs = o.min_runs, .min_time_s = o.min_time_s, .max_time_s = o.max_time_s, .max_runs = o.max_runs, .cpu_samples = o.cpu_samples, .cpu_time_s = o.cpu_time_s, .interval_us = o.interval_us });
    try j.objectField("frames");
    try table.writeFrames(&j);
    try j.objectField("stacks");
    try j.write(table.stacks());
    try table.writeSources(arena, &j, o.source_dirs.items, session.executable);
    try j.objectField("workloads");
    try j.beginArray();
    for (workloads) |w| {
        try j.beginObject();
        try j.objectField("name");
        try j.write(w.name);
        try j.objectField("kind");
        try j.write(@tagName(w.kind));
        try j.objectField("cases");
        try j.beginArray();
        for (w.cases) |c| {
            try j.beginObject();
            try j.objectField("label");
            try j.write(c.label);
            // The swept parameter's value: what `--sizes` replaces. The fit
            // is against `x`, which differs when `measure` sets the axis.
            try j.objectField("size");
            try j.write(if (c.sweep) |n| n else c.size);
            try j.objectField("x");
            try j.write(c.size);
            try j.objectField("in_fit");
            try j.write(c.in_fit);
            try j.objectField("params");
            try writeParams(arena, &j, c.params);
            if (c.sizes.len > 0) {
                try j.objectField("sizes");
                try writeParams(arena, &j, c.sizes);
            }
            if (c.seed) |seed| {
                try j.objectField("seed");
                try j.write(seed);
            }
            try j.objectField("at_floor");
            try j.write(c.at_floor);
            try j.objectField("runs");
            try j.write(c.runs);
            // One timed run has no spread: its MAD of 0 is not a measurement.
            try j.objectField("single_run");
            try j.write(c.runs < 2);
            if (c.instances.len > 0) {
                try j.objectField("instances");
                try j.beginArray();
                for (c.instances) |inst| {
                    try j.beginObject();
                    try j.objectField("label");
                    try j.write(inst.label);
                    try j.objectField("seed");
                    try j.write(inst.seed);
                    try j.objectField("runs");
                    try j.write(inst.runs);
                    try j.objectField("failed");
                    try j.write(inst.failed);
                    try j.objectField("metrics");
                    try j.beginObject();
                    for ([_]usize{ 0, 1, 3, 4, 5 }) |m| {
                        if (m == 1 and !counters.available) continue;
                        try j.objectField(metric_names[m]);
                        try j.write(.{ .median = inst.summary[m].median, .mad = inst.summary[m].mad });
                    }
                    try j.endObject();
                    try j.endObject();
                }
                try j.endArray();
            }
            try j.objectField("warmup_runs");
            try j.write(c.warmup_runs);
            // The CPU time a growth limit is judged on, with its relative
            // standard error, and the rounds both come from.
            if (c.cpu_ns > 0) {
                try j.objectField("cpu_ns");
                try j.write(c.cpu_ns);
                try j.objectField("cpu_ns_error");
                try j.write(c.cpu_error);
                try j.objectField("rounds");
                try j.write(c.rounds);
            }
            if (c.profile_missing.len > 0) {
                try j.objectField("profile_missing");
                try j.write(c.profile_missing);
            }
            // When it was measured, from the start of the bench: the order.
            try j.objectField("start_offset_ms");
            try j.write(c.start_offset_ms);
            try j.objectField("wall_ns");
            try j.write(c.wall_ns);
            try j.objectField("cpu_runs");
            try j.write(c.cpu_runs);
            try j.objectField("cpu_wall_ns");
            try j.write(c.cpu_wall_ns);
            try j.objectField("failed");
            try j.write(c.failed);
            // Region time of the timed runs; wall_ns minus this is setup and
            // the runner.
            try j.objectField("measured_ns");
            try j.write(c.measured_ns);
            try j.objectField("wall_capped");
            try j.write(c.wall_capped or c.cpu_wall_capped);
            if (c.cpu_runs > 0) {
                try j.objectField("unwind");
                try j.write(.{
                    .mode = c.unwind.mode,
                    .samples = c.cpu_samples,
                    .rooted = c.unwind.rooted,
                    .incomplete = c.unwind.incomplete,
                    .dropped = c.unwind.dropped,
                    .elided = c.unwind.elided,
                    .too_deep = c.unwind.too_deep,
                    .signals = c.unwind.signals,
                    .ticks = c.unwind.ticks,
                    .max_depth = c.unwind.max_depth,
                    .max_stack_bytes = c.unwind.max_stack_bytes,
                    .handler_ns = c.unwind.handler_ns,
                    .rule_misses = c.unwind.rule_misses,
                    .read_failures = c.unwind.read_failures,
                    .assumed_frame_records = c.unwind.guessed,
                });
            }
            if (c.alloc_profile_allocs > 0) {
                try j.objectField("alloc_stacks");
                try j.write(.{ .allocs = c.alloc_profile_allocs, .incomplete = c.alloc_incomplete });
            }
            try j.objectField("metrics");
            try j.beginObject();
            for (metric_names, 0..) |m, mi| {
                if ((mi == 1 or mi == 2) and !counters.available) continue;
                try j.objectField(m);
                try writeSummary(&j, c.summary[mi], c.values[mi]);
            }
            try j.endObject();
            if (c.alloc_sites.len > 0) {
                try j.objectField("allocation_site_details");
                try j.write(c.alloc_sites);
            }
            try j.objectField("profiles");
            try j.beginObject();
            if (o.cpu) {
                try j.objectField("cpu");
                try writeProfile(&j, "samples", @as(u64, o.interval_us) * 1000, c.cpu);
            }
            if (o.allocs) {
                try j.objectField("allocs");
                try writeProfile(&j, "allocations", null, c.allocs);
                try j.objectField("alloc_bytes");
                try writeProfile(&j, "bytes", null, c.alloc_bytes);
            }
            try j.endObject();
            try j.endObject();
        }
        try j.endArray();
        if (w.kind == .workload) {
            try j.objectField("growth");
            try j.beginArray();
            for (w.growth.items) |g| {
                try j.beginObject();
                try j.objectField("metric");
                try j.write(g.metric);
                try writeGrowth(&j, g.fit);
                try j.objectField("spread");
                try j.write(g.spread);
                if (g.unsettled()) {
                    try j.objectField("reason");
                    try j.write(growthLine(arena, g));
                }
                try j.endObject();
            }
            try j.endArray();
            try j.objectField("axis");
            try j.write(.{ .name = w.axis, .source = @tagName(w.plan.measure) });
            try j.objectField("axes");
            try j.beginArray();
            for (w.axes.items) |a| {
                try j.beginObject();
                try j.objectField("name");
                try j.write(a.name);
                try j.objectField("source");
                try j.write(a.source);
                try j.objectField("at");
                try j.write(a.at);
                try j.objectField("metric");
                try j.write(headlineName());
                if (a.fit) |f| try writeGrowth(&j, f);
                if (a.fit == null or a.unjudged.len > 0) {
                    try j.objectField("reason");
                    try j.write(if (a.unjudged.len > 0) a.unjudged else a.reason);
                }
                try j.objectField("judged");
                try j.write(a.judged);
                try j.objectField("over");
                try j.write(a.over);
                try j.objectField("growth_ruled_out");
                try j.write(a.ruled_out);
                try j.endObject();
            }
            try j.endArray();
            try j.objectField("max_growth");
            if (w.plan.max_growth) |c| {
                try j.write(.{ .declared = c.words(arena), .over = w.ceiling.over, .judged = w.ceiling.judged, .axis = w.ceiling.axis, .growth_ruled_out = w.ceiling.ruled_out, .cannot_be_checked = w.ceiling.never, .note = w.ceiling.note });
            } else try j.write(null);
            if (w.instances > 1) {
                try j.objectField("instances");
                try j.write(w.instances);
            }
        }
        if (w.sentinel_drift) |drift| {
            try j.objectField("sentinel_drift");
            try j.write(drift);
        }
        try j.objectField("functions");
        try writeFunctions(&j, w.functions.items);
        if (w.alloc_functions.items.len > 0) {
            try j.objectField("alloc_functions");
            try writeFunctions(&j, w.alloc_functions.items);
        }
        try j.objectField("findings");
        try j.write(w.findings.items);
        try j.objectField("notes");
        try j.write(w.notes.items);
        // The largest case's allocation sites by requested bytes.
        try j.objectField("allocation_sites");
        try j.write(w.top_sites);
        // The worst case's share of samples (allocations) whose stack
        // reaches the entry point; below `withhold` no function is named.
        try j.objectField("stacks");
        try j.write(.{
            .cpu_complete = if (w.cpu_stacks.profiled) w.cpu_stacks.complete else null,
            .alloc_complete = if (w.alloc_stacks.profiled) w.alloc_stacks.complete else null,
            .withhold_below = Attribution.withhold_below,
            .caveat_below = Attribution.caveat_below,
        });
        try j.endObject();
    }
    try j.endArray();
    try j.objectField("notes");
    try j.write(notes);
    try j.endObject();
    return out.toOwnedSlice();
}

/// A file-name part for `text`: letters, digits, `-` and `_` as they are,
/// every other byte as `%XX`, so distinct names stay distinct and the name
/// can be read back.
fn slug(arena: std.mem.Allocator, text: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_') {
            out.append(arena, ch) catch return "case";
        } else out.print(arena, "%{X:0>2}", .{ch}) catch return "case";
    }
    return out.items;
}

/// One `frame;frame;... weight` line per stack (root first), for
/// flamegraph.pl, speedscope and friends.
fn writeFolded(arena: std.mem.Allocator, table: *const model.Table, path: []const u8, weights: []const [2]u64) !void {
    var buf: std.ArrayList(u8) = .empty;
    const frames = table.frames();
    for (weights) |wt| {
        const full = table.stacks()[@intCast(wt[0])];
        // The platform's own frames above the workload (`Bench.workload!`,
        // `Target`, the entry point) are the same in every stack: leave
        // them out, keeping at least the innermost frame.
        var skip: usize = 0;
        while (skip + 1 < full.len and frames[full[skip]].kind != .roc and frames[full[skip]].kind != .builtin) skip += 1;
        while (skip + 1 < full.len and isHarness(frames[full[skip]])) skip += 1;
        const st = full[skip..];
        for (st, 0..) |fid, i| {
            if (i > 0) try buf.append(arena, ';');
            for (frames[fid].name) |ch| try buf.append(arena, if (ch == ';' or ch == ' ' or ch == '\n') '_' else ch);
        }
        try buf.print(arena, " {d}\n", .{wt[1]});
    }
    try quality.atomicWrite(arena, path, buf.items);
}

// ---------------------------------------------------------------------------
// Agent output (see agent.zig)

fn metricWords(metric: []const u8) []const u8 {
    const names = .{
        .{ "ns", "time" },
        .{ "instructions", "instructions" },
        .{ "allocs", "allocations" },
        .{ "alloc_bytes", "requested bytes" },
        .{ "peak_live_bytes", "peak live bytes" },
    };
    inline for (names) |n| if (std.mem.eql(u8, metric, n[0])) return n[1];
    return metric;
}

fn metricIndex(metric: []const u8) usize {
    for (metric_names, 0..) |m, i| if (std.mem.eql(u8, m, metric)) return i;
    return 0;
}

/// A case's median of metric `m`, with its unit.
/// A case's time: within a few ticks of the clock the median is a tick
/// count, so the mean of the runs is given, marked as such.
fn timeValue(arena: std.mem.Allocator, c: *const Case) []const u8 {
    const s = c.summary[0];
    if (s.median < 4 * clock_tick_ns and s.mean > 0) return std.fmt.allocPrint(arena, "~{d:.0} ns (mean)", .{s.mean}) catch "?";
    return agent.fmtDuration(arena, s.median);
}

fn caseValue(arena: std.mem.Allocator, c: *const Case, m: usize) []const u8 {
    const v = c.summary[m].median;
    return switch (m) {
        0 => timeValue(arena, c),
        4, 5, 6 => agent.fmtBytes(arena, v),
        else => agent.fmtCount(arena, v),
    };
}

fn sizeLabel(arena: std.mem.Allocator, c: *const Case) []const u8 {
    if (c.size) |n| return std.fmt.allocPrint(arena, "n={d}", .{n}) catch c.label;
    return c.label;
}

/// `path:line` when the module's file was found, else `module:line`.
fn location(arena: std.mem.Allocator, module: []const u8, line: u32) []const u8 {
    const path = if (bench_sources) |map| (if (map.get(module)) |s| s.path else module) else module;
    if (line == 0) return path;
    return std.fmt.allocPrint(arena, "{s}:{d}", .{ path, line }) catch path;
}

/// A blamed function's name for the agent: a closure by where it is.
fn agentName(arena: std.mem.Allocator, r: FunctionRow) []const u8 {
    if (r.declared_in.len != 0) return std.fmt.allocPrint(arena, "code named {s} (declared in {s}; merged or inlined here)", .{ r.name, r.declared_in }) catch r.name;
    if (isLambda(r.name)) {
        if (closureWords(arena, r.module, lambdaLine(r.name))) |words| return words;
        return "a closure";
    }
    return if (std.mem.startsWith(u8, r.name, "Builtin.")) r.name["Builtin.".len..] else r.name;
}

/// The declaration line and the hot line of a function, from its source.
fn agentExcerpt(doc: *agent.Doc, r: FunctionRow, hot: u32) void {
    const text = sourceText(r.module) orelse return;
    const decl = if (isLambda(r.name)) lambdaLine(r.name) else r.decl_line;
    if (decl != 0 and hot >= decl and hot - decl <= 4) {
        agent.excerpt(doc, text, decl, hot);
    } else {
        if (decl != 0) agent.excerpt(doc, text, decl, decl);
        if (hot != 0 and hot != decl) agent.excerpt(doc, text, hot, hot);
    }
}

fn sameBlame(x: []const Blamed, y: []const Blamed) bool {
    if (x.len == 0 or x.len != y.len) return false;
    for (x) |a| {
        const found = for (y) |b| {
            if (std.mem.eql(u8, a.row.name, b.row.name) and std.mem.eql(u8, a.row.module, b.row.module)) break true;
        } else false;
        if (!found) return false;
    }
    return true;
}

const Ranked = struct { w: *const Workload, f: *const Finding };

/// The comparison state a later run reads: per workload, each case's medians
/// and the growth, in the same shape as bench.json's workloads. It is small,
/// and a run that measures some workloads keeps the others' entries, so a
/// filtered re-run still compares every workload with its last measurement.
pub const summary_schema = "roc-star-bench-summary/0";
pub const summary_name = "bench-summary.json";

/// What the comparison was made against, or why none was made.
const Previous = struct {
    value: ?std.json.Value = null,
    /// "bench-summary.json" or "bench.json" when found.
    source: []const u8 = "",
    /// Why there is nothing to compare with.
    reason: []const u8 = "",
};

fn readAll(arena: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try arena.dupeSentinel(u8, path, 0);
    const file = native.fopen(path_z.ptr, "rb") orelse return error.FileNotFound;
    defer _ = std.c.fclose(file);
    var bytes: std.ArrayList(u8) = .empty;
    var chunk: [65536]u8 = undefined;
    while (true) {
        const n = std.c.fread(&chunk, 1, chunk.len, file);
        if (n == 0) break;
        try bytes.appendSlice(arena, chunk[0..n]);
    }
    return bytes.items;
}

fn parseWithSchema(arena: std.mem.Allocator, path: []const u8, want: []const u8) !std.json.Value {
    const bytes = try readAll(arena, path);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return error.NotJson;
    const s = jsonField(value, "schema") orelse return error.OtherSchema;
    if (s != .string or !std.mem.eql(u8, s.string, want)) return error.OtherSchema;
    return value;
}

/// The state an earlier run left in `dir`: its summary, else its bench.json.
fn loadPrevious(arena: std.mem.Allocator, dir: []const u8) Previous {
    const summary_path = std.fs.path.join(arena, &.{ dir, summary_name }) catch return .{ .reason = "out of memory" };
    if (parseWithSchema(arena, summary_path, summary_schema)) |v| return .{ .value = v, .source = summary_name } else |_| {}
    const json_path = std.fs.path.join(arena, &.{ dir, "bench.json" }) catch return .{ .reason = "out of memory" };
    if (parseWithSchema(arena, json_path, schema)) |v| return .{ .value = v, .source = "bench.json" } else |err| return .{ .reason = switch (err) {
        error.FileNotFound => "no earlier bench.json or bench-summary.json in the output directory",
        error.OtherSchema => "the earlier bench.json is in another format",
        error.NotJson => "the earlier bench.json is not valid JSON",
        else => "the earlier bench.json could not be read",
    } };
}

/// Raise this when a change to the host moves the measured figures of a program
/// that did not change: figures of two versions are not compared.
const measurement_version = "roc-star-bench-measurement/1";

/// What two runs must share for their figures to be compared.
const Build = struct {
    instrumented: bool,
    system: []const u8,
    measurement: []const u8,

    fn current() Build {
        return .{
            .instrumented = session.instrumented,
            .system = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag),
            .measurement = measurement_version,
        };
    }

    /// Why the figures of an earlier workload are not comparable with this
    /// run's. The build is recorded with each workload, since a summary keeps
    /// the ones a later run left out.
    fn differs(now: Build, arena: std.mem.Allocator, previous: std.json.Value, old: std.json.Value) ?[]const u8 {
        const was = std.json.parseFromValueLeaky(Build, arena, jsonField(old, "build") orelse jsonField(previous, "build") orelse return "the previous run did not record how it was built", .{ .ignore_unknown_fields = true }) catch return "the previous run did not record how it was built";
        if (was.instrumented != now.instrumented) return if (was.instrumented) "the previous build was instrumented (--fuzz) and this one is not" else "this build is instrumented (--fuzz) and the previous one was not";
        if (!std.mem.eql(u8, was.system, now.system)) return std.fmt.allocPrint(arena, "the previous run was on {s} and this one is on {s}", .{ was.system, now.system }) catch "the systems differ";
        if (!std.mem.eql(u8, was.measurement, now.measurement)) return "another version of roc-star measured the previous run";
        return null;
    }
};

/// This run's workloads, then the earlier summary's workloads this run did
/// not measure and the suite still has.
fn buildSummary(arena: std.mem.Allocator, workloads: []const Workload, previous: ?std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try j.beginObject();
    try j.objectField("schema");
    try j.write(summary_schema);
    try j.objectField("instrumented");
    try j.write(session.instrumented);
    try j.objectField("workloads");
    try j.beginArray();
    for (workloads) |*w| {
        try j.beginObject();
        try j.objectField("name");
        try j.write(w.name);
        try j.objectField("build");
        try j.write(Build.current());
        try j.objectField("cases");
        try j.beginArray();
        for (w.cases) |*c| {
            if (c.failed != null) continue;
            try j.beginObject();
            try j.objectField("label");
            try j.write(c.label);
            try j.objectField("runs");
            try j.write(c.runs);
            try j.objectField("metrics");
            try j.beginObject();
            for ([_]usize{ 0, 1, 3, 4, 5 }) |m| {
                if (m == 1 and !counters.available) continue;
                try j.objectField(metric_names[m]);
                try j.write(.{ .median = c.summary[m].median, .mad = c.summary[m].mad });
            }
            try j.endObject();
            try j.endObject();
        }
        try j.endArray();
        try j.objectField("growth");
        try j.beginArray();
        for (w.growth.items) |g| {
            var buf: [96]u8 = undefined;
            try j.write(.{ .metric = g.metric, .exponent = g.fit.exponent, .class = g.fit.label(&buf) });
        }
        try j.endArray();
        try j.endObject();
    }
    if (previous) |p| if (jsonField(p, "workloads")) |list| if (list == .array) for (list.array.items) |old| {
        const name = jsonField(old, "name") orelse continue;
        if (name != .string) continue;
        const measured = for (workloads) |*w| {
            if (std.mem.eql(u8, w.name, name.string)) break true;
        } else false;
        if (!measured and inSuite(name.string)) try j.write(old);
    };
    try j.endArray();
    try j.endObject();
    return out.toOwnedSlice();
}

fn jsonField(v: std.json.Value, name: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(name) else null;
}

fn jsonNumber(v: ?std.json.Value) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

fn previousWorkload(previous: std.json.Value, name: []const u8) ?std.json.Value {
    const list = jsonField(previous, "workloads") orelse return null;
    if (list != .array) return null;
    for (list.array.items) |w| {
        const n = jsonField(w, "name") orelse continue;
        if (n == .string and std.mem.eql(u8, n.string, name)) return w;
    }
    return null;
}

fn previousMedian(w: std.json.Value, label: []const u8, metric: []const u8) ?f64 {
    const cases = jsonField(w, "cases") orelse return null;
    if (cases != .array) return null;
    for (cases.array.items) |c| {
        const l = jsonField(c, "label") orelse continue;
        if (l != .string or !std.mem.eql(u8, l.string, label)) continue;
        return jsonNumber(jsonField(jsonField(jsonField(c, "metrics") orelse return null, metric) orelse return null, "median"));
    }
    return null;
}

fn shapeKey(label: []const u8) []const u8 {
    // "exponential: about 4.40x per unit" and "irregular: varies 19x" keep
    // their kind; the figure moves from run to run.
    if (std.mem.indexOfScalar(u8, label, ':')) |colon| if (std.mem.startsWith(u8, label, "exponential") or std.mem.startsWith(u8, label, "irregular")) return label[0..colon];
    if (!std.mem.startsWith(u8, label, "n^")) return label;
    const space = std.mem.indexOfScalar(u8, label, ' ') orelse return label;
    return label[space + 1 ..];
}

fn previousClass(w: std.json.Value, metric: []const u8) ?[]const u8 {
    const growth = jsonField(w, "growth") orelse return null;
    if (growth != .array) return null;
    for (growth.array.items) |g| {
        const m = jsonField(g, "metric") orelse continue;
        if (m != .string or !std.mem.eql(u8, m.string, metric)) continue;
        const c = jsonField(g, "class") orelse return null;
        return if (c == .string) c.string else null;
    }
    return null;
}

fn previousRuns(w: std.json.Value, label: []const u8) ?f64 {
    const cases = jsonField(w, "cases") orelse return null;
    if (cases != .array) return null;
    for (cases.array.items) |c| {
        const l = jsonField(c, "label") orelse continue;
        if (l != .string or !std.mem.eql(u8, l.string, label)) continue;
        return jsonNumber(jsonField(c, "runs"));
    }
    return null;
}

fn previousMad(w: std.json.Value, label: []const u8, metric: []const u8) ?f64 {
    const cases = jsonField(w, "cases") orelse return null;
    if (cases != .array) return null;
    for (cases.array.items) |c| {
        const l = jsonField(c, "label") orelse continue;
        if (l != .string or !std.mem.eql(u8, l.string, label)) continue;
        return jsonNumber(jsonField(jsonField(jsonField(c, "metrics") orelse return null, metric) orelse return null, "mad"));
    }
    return null;
}

fn previousExponent(w: std.json.Value, metric: []const u8) ?f64 {
    const growth = jsonField(w, "growth") orelse return null;
    if (growth != .array) return null;
    for (growth.array.items) |g| {
        const m = jsonField(g, "metric") orelse continue;
        if (m == .string and std.mem.eql(u8, m.string, metric)) return jsonNumber(jsonField(g, "exponent"));
    }
    return null;
}

/// "30.53 M ±0% -> 511.7 k ±0% (59.7x less)", for a count: a difference
/// smaller than three combined standard errors, or than 1%, is within noise.
/// Two launches of one program take times that differ by far more than the
/// runs inside each one show, so one launch of each never shows a change of
/// time: both values are given and nothing is claimed.
fn changeWords(arena: std.mem.Allocator, m: usize, before: f64, before_mad: ?f64, before_runs: f64, after_case: *const Case) []const u8 {
    var shadow = after_case.*;
    shadow.summary[m].median = before;
    const after = after_case.summary[m].median;
    const after_mad = after_case.summary[m].mad;
    const spread = struct {
        fn f(a: std.mem.Allocator, mad: ?f64, median: f64) []const u8 {
            const d = mad orelse return "";
            if (median <= 0) return "";
            return std.fmt.allocPrint(a, " ±{d:.0}%", .{100 * d / median}) catch "";
        }
    }.f;
    const was = std.fmt.allocPrint(arena, "{s}{s}", .{ caseValue(arena, &shadow, m), spread(arena, before_mad, before) }) catch "";
    const now = std.fmt.allocPrint(arena, "{s}{s}", .{ caseValue(arena, after_case, m), spread(arena, after_mad, after) }) catch "";
    if (m == 0) return std.fmt.allocPrint(arena, "{s} -> {s} (not judged)", .{ was, now }) catch "";
    if (before <= 0 or after <= 0) return std.fmt.allocPrint(arena, "{s} -> {s}", .{ was, now }) catch "";
    const ratio = if (after < before) before / after else after / before;
    const direction = if (after < before) "less" else "more";
    // The two medians differ beyond noise when their difference passes
    // three combined standard errors (MAD scaled, over the square root of
    // the runs), 1%, and for instructions the jitter between processes.
    const se = struct {
        fn f(mad: f64, runs: f64) f64 {
            return 1.4826 * mad * 1.2533 / @sqrt(@max(runs, 1));
        }
    }.f;
    const se_before = se(before_mad orelse 0, before_runs);
    const se_after = se(after_mad, @floatFromInt(after_case.runs));
    const noise = @max(3 * @sqrt(se_before * se_before + se_after * se_after), 0.01 * @max(before, after), if (m == 1) instructionJitter() else 0);
    if (@abs(after - before) <= noise) return std.fmt.allocPrint(arena, "{s} -> {s} (within noise)", .{ was, now }) catch "";
    if (ratio >= 100) return std.fmt.allocPrint(arena, "{s} -> {s} ({d:.0}x {s})", .{ was, now, ratio, direction }) catch "";
    if (ratio >= 10) return std.fmt.allocPrint(arena, "{s} -> {s} ({d:.1}x {s})", .{ was, now, ratio, direction }) catch "";
    return std.fmt.allocPrint(arena, "{s} -> {s} ({d:.2}x {s})", .{ was, now, ratio, direction }) catch "";
}

fn printChanges(doc: *agent.Doc, arena: std.mem.Allocator, workloads: []const Workload, previous: std.json.Value, source: []const u8) void {
    doc.section("Change since the previous run");
    doc.p("compared with the {s} the previous run left here; time is not judged: one launch of each build does not show a change of time\n", .{source});
    for (workloads) |*w| {
        // A limit without cases: nothing was measured.
        if (w.cases.len == 0) continue;
        const old = previousWorkload(previous, w.name) orelse {
            doc.p("- {s}: new workload\n", .{w.name});
            continue;
        };
        if (Build.current().differs(arena, previous, old)) |why| {
            doc.p("- {s}: not compared: {s}\n", .{ w.name, why });
            continue;
        }
        // The largest case both runs measured.
        var shared: ?*const Case = null;
        for (w.cases) |*cc| if (cc.failed == null and previousMedian(old, cc.label, "ns") != null) {
            shared = cc;
        };
        const c = shared orelse &w.cases[w.cases.len - 1];
        if (w.kind == .scenario) doc.p("- {s}:", .{w.name}) else doc.p("- {s} at {s}:", .{ w.name, sizeLabel(arena, c) });
        var first = true;
        for ([_]usize{ 0, 1, 3, 4, 5 }) |m| {
            if (m == 1 and !counters.available) continue;
            const before = previousMedian(old, c.label, metric_names[m]) orelse continue;
            doc.p("{s} {s} {s}", .{ if (first) "" else ";", metricWords(metric_names[m]), changeWords(arena, m, before, previousMad(old, c.label, metric_names[m]), previousRuns(old, c.label) orelse 10, c) });
            first = false;
        }
        if (first) doc.raw(" no matching case in the previous run");
        doc.raw("\n");
        var grew = false;
        for ([_][]const u8{ "instructions", "alloc_bytes" }) |metric| {
            const before = previousExponent(old, metric) orelse continue;
            const now = growthOf(w, metric) orelse continue;
            const was = previousClass(old, metric);
            const shape = shapeWords(arena, now) catch "";
            // "n^1.38 (super-linear)" and "n^1.37 (super-linear)" are one shape.
            const reshaped = was != null and !std.mem.eql(u8, shapeKey(was.?), shapeKey(shape));
            if (@abs(before - now.exponent) < 0.1 and !reshaped) continue;
            doc.p("{s}{s} n^{d:.2} -> n^{d:.2}", .{ if (grew) "; " else "  growth over these sizes: ", metricWords(metric), before, now.exponent });
            if (reshaped) doc.p(" ({s} -> {s})", .{ was.?, shape });
            grew = true;
        }
        if (grew) doc.raw("\n");
    }
    // Workloads the earlier state has and this run did not measure: left
    // out by a name filter, or gone from the suite.
    var absent: std.ArrayList(u8) = .empty;
    var gone: std.ArrayList(u8) = .empty;
    if (jsonField(previous, "workloads")) |list| if (list == .array) for (list.array.items) |old| {
        const name = jsonField(old, "name") orelse continue;
        if (name != .string) continue;
        const here = for (workloads) |*w| {
            if (std.mem.eql(u8, w.name, name.string)) break true;
        } else false;
        if (here) continue;
        const list_ = if (inSuite(name.string)) &absent else &gone;
        list_.print(arena, "{s}{s}", .{ if (list_.items.len == 0) "" else ", ", name.string }) catch {};
    };
    if (absent.items.len > 0) doc.p("- not measured in this run (kept for later comparisons): {s}\n", .{absent.items});
    if (gone.items.len > 0) doc.p("- no longer in the suite (removed or renamed; dropped from the saved summary): {s}\n", .{gone.items});
}

const AgentContext = struct {
    /// `--fail-on=super-linear` was given.
    super_linear: bool = false,
    /// The state the previous run left at the same output path.
    previous: Previous = .{},
    executable: []const u8,
    /// The options given, to repeat in the commands printed.
    flags: []const []const u8,
    json_path: []const u8,
    folded_dir: []const u8,
    notes: []const []const u8,
    total_ns: u64,
    exit_code: u8 = 0,
};

fn benchCommand(arena: std.mem.Allocator, ctx: *const AgentContext, workload: ?[]const u8) []const u8 {
    const named: []const []const u8 = if (workload) |name| &.{name} else &.{};
    const argv = std.mem.concat(arena, []const u8, &.{ &.{ ctx.executable, "bench" }, named, ctx.flags, &.{agent.flag} }) catch return "";
    return commands.line(arena, argv);
}

fn failedWord(c: *const Case) []const u8 {
    return if (c.unfinished) "NOT JUDGED" else "FAILED";
}

const FailedCase = struct {
    w: *const Workload,
    c: *const Case,
    message: []const u8,
};

/// In how many workloads the headline's growth was known: silence about the
/// others is not an answer.
fn fittedWords(arena: std.mem.Allocator, workloads: []const Workload) []const u8 {
    var known: usize = 0;
    for (workloads) |*w| if (headlineRow(w)) |row| {
        known += @intFromBool(!row.unsettled() and row.fit.low != .irregular);
    };
    return std.fmt.allocPrint(arena, " in the {d} of {d} workload{s} whose {s} could be fitted", .{ known, workloads.len, if (workloads.len == 1) "" else "s", headlineName() }) catch "";
}

fn formatAgent(arena: std.mem.Allocator, table: *const model.Table, workloads: []const Workload, ctx: *const AgentContext) agent.Doc {
    var doc = agent.Doc.init(arena);
    var failed_cases: std.ArrayList(FailedCase) = .empty;
    var ranked: std.ArrayList(Ranked) = .empty;
    var major: usize = 0;
    var minor: usize = 0;
    var growing: usize = 0;
    var waste: usize = 0;
    var worst_growth: ?Ranked = null;
    for (workloads) |*w| {
        for (w.cases) |*c| {
            if (c.failed) |message| {
                failed_cases.append(arena, .{ .w = w, .c = c, .message = message }) catch {};
            }
        }
        var grows = false;
        for (w.ranked.items) |*f| {
            if (f.severity == .info and f.growth != null) continue;
            ranked.append(arena, .{ .w = w, .f = f }) catch {};
            if (f.growth == null) {
                if (f.sites.len > 0) waste += 1;
                continue;
            }
            if (f.ceiling) continue;
            if (f.severity != .info and (worst_growth == null or f.score > worst_growth.?.f.score or (f.severity == .major and worst_growth.?.f.severity != .major))) worst_growth = .{ .w = w, .f = f };
            switch (f.severity) {
                .major => major += 1,
                .minor => minor += 1,
                .info => {},
            }
            if (f.severity != .info) grows = true;
        }
        if (grows) growing += 1;
    }
    std.mem.sort(Ranked, ranked.items, {}, struct {
        fn more(_: void, x: Ranked, y: Ranked) bool {
            if (x.f.score != y.f.score) return x.f.score > y.f.score;
            return @backingInt(x.f.severity) < @backingInt(y.f.severity);
        }
    }.more);

    doc.p("# roc-star bench: {s} ({d} workload{s})\n", .{ std.fs.path.basename(ctx.executable), workloads.len, if (workloads.len == 1) "" else "s" });
    const waste_words: []const u8 = if (waste == 0) "" else std.fmt.allocPrint(arena, "; {d} finding{s} of allocation waste", .{ waste, if (waste == 1) "" else "s" }) catch "";
    var over: std.ArrayList(u8) = .empty;
    var over_count: usize = 0;
    var declared: usize = 0;
    var unchecked: std.ArrayList(u8) = .empty;
    for (workloads) |*w| {
        if (w.plan.max_growth != null) declared += 1;
        if (w.ceiling.never) unchecked.print(arena, "{s}{s}", .{ if (unchecked.items.len == 0) "" else ", ", w.name }) catch {};
        if (!w.ceiling.over) continue;
        over_count += 1;
        over.print(arena, "{s}{s} ({s} grow {s} against {s}; max_growth {s})", .{ if (over.items.len == 0) "" else "; ", w.name, judgedName(), growPhrase(arena, w.ceiling.growth.?, null) catch "?", w.ceiling.axis, w.plan.max_growth.?.words(arena) }) catch {};
    }
    // Only a case whose own code failed is a failure.
    var broken: usize = 0;
    var first_broken: ?usize = null;
    for (failed_cases.items, 0..) |fc, i| if (!fc.c.unfinished) {
        broken += 1;
        if (first_broken == null) first_broken = i;
    };
    const unjudged = failed_cases.items.len - broken;
    if (first_broken) |at| {
        const first = failed_cases.items[at];
        doc.p("verdict: FAIL (exit {d}): {d} case{s} failed", .{ ctx.exit_code, broken, if (broken == 1) "" else "s" });
        if (over_count > 0) {
            doc.p("; {d} of {d} workloads with a declared max_growth grow faster: {s}\n", .{ over_count, declared, over.items });
        } else doc.p(" (first: {s} / {s}: {s})\n", .{ first.w.name, sizeLabel(arena, first.c), first.message });
    } else if (unjudged > 0 and over_count == 0) {
        const first = failed_cases.items[0];
        doc.p("verdict: INCONCLUSIVE (exit {d}): {d} case{s} not judged (first: {s} / {s}: {s})\n", .{ ctx.exit_code, unjudged, if (unjudged == 1) "" else "s", first.w.name, sizeLabel(arena, first.c), first.message });
    } else if (over_count > 0) {
        doc.p("verdict: FAIL (exit {d}): {d} of {d} workloads with a declared max_growth grow faster: {s}\n", .{ ctx.exit_code, over_count, declared, over.items });
    } else if (unchecked.items.len > 0 and ctx.exit_code != 0) {
        doc.p("verdict: INCONCLUSIVE (exit {d}): the max_growth of {s} cannot be checked; {s}\n", .{ ctx.exit_code, unchecked.items, benchmark_fault });
    }
    const growth_label: []const u8 = if (over_count > 0 or failed_cases.items.len > 0 or (unchecked.items.len > 0 and ctx.exit_code != 0)) "growth" else "verdict";
    if (worst_growth) |worst| {
        doc.p("{s}: {d} major and {d} minor finding{s} of super-linear growth or a step in {d} of {d} workloads; worst: {s}: {s} grow {s}{s}\n", .{
            growth_label,                major,                                               minor,       if (major + minor == 1) "" else "s", growing, workloads.len, worst.w.name,
            metricWords(worst.f.metric), growPhrase(arena, worst.f.growth.?, null) catch "?", waste_words,
        });
    } else if (ranked.items.len > 0) {
        doc.p("{s}: no {s}super-linear growth found{s}{s}; the findings below say where the time and the bytes go\n", .{ growth_label, if (over_count > 0) "other " else "", fittedWords(arena, workloads), waste_words });
    } else doc.p("{s}: no {s}super-linear growth found{s}\n", .{ growth_label, if (over_count > 0) "other " else "", fittedWords(arena, workloads) });
    if (declared > 0) {
        doc.p("{s}\n", .{limitWords(arena, workloads)});
        for (workloads) |*w| if (w.plan.max_growth != null and !w.ceiling.judged) doc.p("- {s}{s}: {s}\n", .{ if (w.ceiling.never) "" else "not judged: ", w.name, w.ceiling.note });
    }
    if (ctx.super_linear) doc.p("{s}", .{superLinearLines(arena, workloads)});
    doc.p("build: {s}; debug info: {s}; instruction counts: {s}; measured in {d:.1} s\n", .{
        if (session.instrumented) "instrumented (--fuzz), numbers distorted" else "plain (no --fuzz)",
        if (table.debug_info) "yes" else "no",
        if (counters.available) "yes" else "no",
        @as(f64, @floatFromInt(ctx.total_ns)) / 1e9,
    });
    if (busy) |b| doc.p("WARNING: {s}\n", .{b});
    if (worstSentinelDrift(workloads)) |drift| if (@abs(drift) > 0.05) {
        doc.p("WARNING: sentinel drift {s} (machine speed changed during the run)\n", .{fmtDriftPct(arena, drift)});
    };

    doc.section("Findings");
    if (failed_cases.items.len == 0 and ranked.items.len == 0) doc.raw("none\n");
    for (failed_cases.items, 1..) |fc, number| {
        doc.p("### {d}. {s} / {s}: {s}\n", .{ number, fc.w.name, sizeLabel(arena, fc.c), failedWord(fc.c) });
        doc.p("- evidence: {s}\n", .{fc.message});
        if (fc.c.runs > 0) doc.p("- {s}: {d}\n", .{ if (fc.c.instances.len > 0) "runs of the instances that did not fail" else "completed runs before failure", fc.c.runs });
        doc.p("- re-check: `{s}`\n", .{benchCommand(arena, ctx, fc.w.name)});
    }
    for (ranked.items, 0..) |item, rank_idx| {
        const number = failed_cases.items.len + rank_idx + 1;
        const w = item.w;
        const f = item.f;
        const largest = &w.cases[w.largest orelse w.cases.len - 1];
        const again = benchCommand(arena, ctx, w.name);
        if (f.growth) |g| {
            const m = metricIndex(f.metric);
            const tag: []const u8 = if (f.ceiling) std.fmt.allocPrint(arena, " against {s} [over max_growth {s}]", .{ w.ceiling.axis, w.plan.max_growth.?.words(arena) }) catch "" else if (f.severity == .minor) " [minor]" else "";
            doc.p("### {d}. {s}: {s} grow {s}{s}\n", .{ number, w.name, metricWords(f.metric), growPhrase(arena, g, null) catch "?", tag });
            const smallest = &w.cases[0];
            doc.p("- evidence: {s} {s} at {s} -> {s} at {s}; fitted as {s}", .{ metricWords(f.metric), caseValue(arena, smallest, m), sizeLabel(arena, smallest), caseValue(arena, largest, m), sizeLabel(arena, largest), growthWords(arena, g, m) catch "?" });
            if (g.step_to == 0 and g.low != .exponential and g.low != .irregular and g.low != .exponential_or_worse) doc.p(" (exponent of the growing part {d:.2}, plausible {d:.2} to {d:.2})", .{ g.power, g.power_low, g.power_high });
            doc.raw(";");
            var first = true;
            for (w.growth.items) |gr| {
                if (std.mem.eql(u8, gr.metric, f.metric) or std.mem.eql(u8, gr.metric, "cycles") or std.mem.eql(u8, gr.metric, "realloc_moved_bytes")) continue;
                doc.p("{s} {s} {s}", .{ if (first) "" else ",", metricWords(gr.metric), shapeWords(arena, gr.fit) catch "?" });
                first = false;
            }
            doc.raw("\n");
            // What the allocation growths say about the cause.
            if (std.mem.eql(u8, f.metric, "alloc_bytes")) if (growthOf(w, "allocs")) |count_growth| {
                const per = g.power - powerOf(count_growth);
                if (per >= 0.5) {
                    doc.p("- reading: allocations grow {s} but bytes per allocation as about n^{d:.1}: each step allocates (copies) something whose size grows with n, such as a whole list or string\n", .{ growPhrase(arena, count_growth, null) catch "?", per });
                } else if (count_growth.superLinear() and count_growth.power >= 1.5) {
                    doc.p("- reading: the number of allocations itself grows {s}: something allocates inside a loop nested in another\n", .{growPhrase(arena, count_growth, null) catch "?"});
                }
            };
        } else if (f.sites.len > 0) {
            doc.p("### {d}. {s}: {s}\n", .{ number, w.name, f.text });
            doc.raw("- sites (bytes requested in one run of the largest case):\n");
            for (f.sites) |site| doc.p("  - {s}\n", .{siteWords(arena, site)});
            doc.p("- re-check: `{s}`\n", .{again});
            continue;
        } else {
            doc.p("### {d}. {s}: where the time goes ({s}, {d} case{s}, no growth to fit)\n", .{ number, w.name, @tagName(w.kind), w.cases.len, if (w.cases.len == 1) "" else "s" });
            doc.p("- evidence: {s} per run, {s} allocations, {s} requested at {s}\n", .{ caseValue(arena, largest, 0), caseValue(arena, largest, 3), caseValue(arena, largest, 4), sizeLabel(arena, largest) });
        }
        var earlier: ?usize = null;
        for (ranked.items[0..rank_idx], 0..) |prev, prev_idx| {
            if (sameBlame(prev.f.blame, f.blame)) {
                earlier = failed_cases.items.len + prev_idx + 1;
                break;
            }
        }
        const unit: []const u8 = if (f.profile == .cpu) "CPU samples" else "requested bytes";
        if (f.blame.len == 0) {
            doc.raw("- blamed: no function carries a large part of it; see the self time under Workloads\n");
        } else if (earlier) |k| {
            doc.p("- blamed: the same functions as finding {d} ({s}: ", .{ k, unit });
            for (f.blame, 0..) |x, i| doc.p("{s}{s} {d:.1}%", .{ if (i == 0) "" else ", ", agentName(arena, x.row), x.row.share_largest * 100 });
            doc.raw(")\n");
        } else {
            if (f.growth != null) {
                const part = explained(f.blame);
                if (part < 0.5) {
                    doc.p("- blamed (share of {s} at {s}; they carry only {d:.0}% of the growth, the rest is spread over functions none of which carries 15%):\n", .{ unit, sizeLabel(arena, largest), part * 100 });
                } else doc.p("- blamed (share of {s} at {s}; together they carry {d:.0}% of the growth):\n", .{ unit, sizeLabel(arena, largest), part * 100 });
            } else doc.p("- hot functions (inclusive share of {s} at {s}):\n", .{ unit, sizeLabel(arena, largest) });
            for (f.blame) |x| {
                doc.p("  - {s} at {s}: {d:.1}%", .{ agentName(arena, x.row), location(arena, x.row.module, x.line), x.row.share_largest * 100 });
                if (f.growth != null) if (x.row.fit) |rf| doc.p(", grows {s}", .{growPhrase(arena, rf, null) catch "?"});
                if (x.path.len > 0) {
                    doc.raw("; via ");
                    for (x.path, 0..) |name, i| doc.p("{s}{s}", .{ if (i == 0) "" else " > ", name });
                }
                doc.raw("\n");
                agentExcerpt(&doc, x.row, x.line);
            }
        }
        doc.p("- re-check: `{s}`\n", .{again});
    }

    if (ctx.previous.value) |previous| {
        printChanges(&doc, arena, workloads, previous, ctx.previous.source);
    } else {
        doc.section("Change since the previous run");
        doc.p("none: {s}\n", .{ctx.previous.reason});
    }

    doc.section("Workloads");
    for (workloads) |*w| {
        doc.p("### {s} ({s}, {d} case{s}{s})\n", .{ w.name, @tagName(w.kind), w.cases.len, if (w.cases.len == 1) "" else "s", workloadWords(arena, w) });
        if (w.plan.max_growth) |c| doc.p("max_growth {s}: {s}\n", .{ c.words(arena), ceilingWords(arena, w) });
        if (w.sentinel_drift) |drift| doc.p("sentinel drift: {s}{s}\n", .{ fmtDriftPct(arena, drift), if (@abs(drift) > 0.05) " (machine speed drifted over the run)" else "" });
        for (w.axes.items) |a| {
            if (std.mem.eql(u8, a.name, w.axis) and w.axes.items.len == 1) continue;
            doc.p("- {s} {s}: {s}\n", .{ metricWords(headlineName()), axisTitle(arena, a), if (a.fit) |f| (growthWords(arena, f, metricIndex(headlineName())) catch "?") else a.reason });
        }
        if (w.growth.items.len > 0) {
            doc.raw("growth (fixed cost + the part that grows):\n");
            for (w.growth.items) |g| {
                if (std.mem.eql(u8, g.metric, "cycles") or std.mem.eql(u8, g.metric, "realloc_moved_bytes")) continue;
                doc.p("- {s}: {s}\n", .{ metricWords(g.metric), growthLine(arena, g) });
            }
        }
        if (w.cases.len == 0) continue;
        // At most three cases: the smallest, one in the middle, the largest.
        var picks: [3]usize = .{ 0, w.cases.len / 2, w.cases.len - 1 };
        var n_picks: usize = 3;
        if (w.cases.len <= 3) {
            for (0..w.cases.len) |i| picks[i] = i;
            n_picks = w.cases.len;
        }
        doc.p("| case | time | {s}allocs | requested | peak live |\n|---|---:|{s}---:|---:|---:|\n", .{ if (counters.available) "instructions | " else "", if (counters.available) "---:|" else "" });
        for (picks[0..n_picks]) |i| {
            const c = &w.cases[i];
            if (c.failed) |message| {
                doc.p("| {s} | {s}: {s} |\n", .{ sizeLabel(arena, c), failedWord(c), message });
                continue;
            }
            doc.p("| {s} | {s} | ", .{ sizeLabel(arena, c), caseValue(arena, c, 0) });
            if (counters.available) doc.p("{s} | ", .{caseValue(arena, c, 1)});
            doc.p("{s} | {s} | {s} |\n", .{ caseValue(arena, c, 3), caseValue(arena, c, 4), caseValue(arena, c, 5) });
        }
        if (w.cases.len > n_picks) doc.p("({d} of {d} cases shown; all are in the JSON report)\n", .{ n_picks, w.cases.len });
        if (w.top_sites.len > 0) {
            doc.p("allocation sites (at {s}, by bytes):", .{w.top_sites_at});
            for (w.top_sites, 0..) |site, i| doc.p("{s} {s}", .{ if (i == 0) "" else ";", siteWords(arena, site) });
            doc.raw("\n");
        }
        var largest: ?*const Case = null;
        for (w.cases) |*c| if (c.cpu_total > 0) {
            largest = c;
        };
        if (largest) |c| if (c.cpu_total < min_shown_samples) {
            doc.p("self time at {s}: {d} samples are too few to show\n", .{ sizeLabel(arena, c), c.cpu_total });
        } else {
            const pairs = selfTime(arena, table, c);
            doc.p("self time at {s}:", .{sizeLabel(arena, c)});
            var listed: usize = 0;
            var copying = false;
            for (pairs) |pr| {
                if (listed == 3) break;
                if (std.mem.startsWith(u8, pr.name, "<unnamed")) continue;
                const name = if (std.mem.startsWith(u8, pr.name, "dev_wrappers.roc_builtins_")) pr.name["dev_wrappers.roc_builtins_".len..] else pr.name;
                doc.p("{s} {s} {d:.1}%", .{ if (listed == 0) "" else ",", name, 100 * @as(f64, @floatFromInt(pr.w)) / @as(f64, @floatFromInt(c.cpu_total)) });
                if (std.mem.eql(u8, name, "memmove") or std.mem.eql(u8, name, "memcpy")) copying = true;
                listed += 1;
            }
            doc.raw(if (copying) " (memmove/memcpy: the time is spent copying bytes)\n" else "\n");
        };
    }

    doc.section("Limits");
    var limits: usize = 0;
    var unsettled: std.ArrayList(u8) = .empty;
    if (session.instrumented) {
        doc.raw("- build: instrumented (--fuzz): coverage counters and comparison tracing inflate every number, often several-fold; rebuild with `roc build --debug` to benchmark\n");
        limits += 1;
    }
    if (!table.debug_info) {
        doc.raw("- no debug info: functions are addresses; rebuild with --debug\n");
        limits += 1;
    }
    if (!counters.available) {
        doc.raw("- hardware counters are unavailable\n");
        limits += 1;
    }
    for (workloads) |*w| {
        if (w.sentinel_drift) |drift| if (@abs(drift) > 0.05) {
            doc.p("- {s}: sentinel drift {s} (machine speed changed during the run)\n", .{ w.name, fmtDriftPct(arena, drift) });
            limits += 1;
        };
        for (w.cases) |*c| if (c.failed) |message| {
            doc.p("- {s} / {s}: {s}: {s}\n", .{ w.name, sizeLabel(arena, c), failedWord(c), message });
            limits += 1;
        };
        if (stacksWords(arena, w)) |words| {
            doc.p("- {s}: cpu stacks: {s}\n", .{ w.name, words });
            limits += 1;
        }
        for (w.notes.items) |n| {
            doc.p("- {s}: {s}\n", .{ w.name, n });
            limits += 1;
        }
        for (w.growth.items) |g| {
            if (std.mem.eql(u8, g.metric, "cycles") or std.mem.eql(u8, g.metric, "realloc_moved_bytes")) continue;
            if (g.fit.low != g.fit.high) unsettled.print(arena, "{s}{s} {s} ({s})", .{ if (unsettled.items.len == 0) "" else "; ", w.name, metricWords(g.metric), shapeWords(arena, g.fit) catch "?" }) catch {};
        }
        for (w.cases) |*c| {
            if (c.failed != null) continue;
            if (c.runs < 10) {
                doc.p("- {s} / {s}: only {d} timed runs\n", .{ w.name, sizeLabel(arena, c), c.runs });
                limits += 1;
            }
            if (c.summary[0].median < 5000) {
                doc.p("- {s} / {s}: a run takes {s}; measurement overhead can affect runs this short\n", .{ w.name, sizeLabel(arena, c), agent.fmtDuration(arena, c.summary[0].median) });
                limits += 1;
                break;
            }
        }
    }
    if (unsettled.items.len > 0) {
        doc.p("- the sizes cannot tell these shapes apart; add sizes or widen their range to settle them: {s}\n", .{unsettled.items});
        limits += 1;
    }
    for (ctx.notes) |n| {
        const few_samples = std.mem.startsWith(u8, n, "cpu: ") and std.mem.indexOf(u8, n, " has only ") != null;
        const incomplete = std.mem.startsWith(u8, n, "cpu: ") and std.mem.indexOf(u8, n, " stack walks stopped short ") != null;
        const mismatch = std.mem.startsWith(u8, n, "allocations: ") and std.mem.indexOf(u8, n, " saw ") != null;
        const skipped = std.mem.startsWith(u8, n, "skipped: ");
        if (few_samples or incomplete or mismatch or skipped) {
            doc.p("- {s}\n", .{n});
            limits += 1;
        }
    }
    var missing: std.ArrayList(u8) = .empty;
    for (workloads) |*w| for (w.ranked.items) |f| for (f.blame) |x| {
        if (x.row.kind != .roc or sourceText(x.row.module) != null) continue;
        if (std.mem.indexOf(u8, missing.items, x.row.module) != null) continue;
        missing.print(arena, "{s}{s}", .{ if (missing.items.len == 0) "" else ", ", x.row.module }) catch {};
    };
    for (model.mismatched.keys(), model.mismatched.values()) |module, refusal| {
        doc.p("- no excerpts from {s}: {s}: {s}\n", .{ module, refusal.path, refusal.reason });
        limits += 1;
    }
    if (if (bench_sources) |map| model.unverifiedNote(arena, map) catch null else null) |note| {
        doc.p("- {s}\n", .{note});
        limits += 1;
    }
    if (missing.items.len > 0) {
        doc.p("- no source found for {s} (searched 4 levels below the current and executable directories); pass --source-dir=DIR for excerpts\n", .{missing.items});
        limits += 1;
    }
    if (limits == 0) doc.raw("none\n");

    doc.section("Next commands");
    var app_source: ?[]const u8 = null;
    if (bench_sources) |map| for (map.values()) |s| {
        if (std.mem.startsWith(u8, s.text, "app ") or std.mem.startsWith(u8, s.text, "app[")) app_source = s.path;
    };
    const label = "rebuild after a change, to a fresh path (macOS can kill a binary replaced in place)";
    if (app_source) |path| doc.command(label, commands.rebuild(arena, false, path, ctx.executable)) else {
        doc.p("- {s}: build your app with `--debug` and the output {s}\n", .{ label, commands.nextBuild(arena, ctx.executable) });
    }
    doc.command("re-run every workload", benchCommand(arena, ctx, null));
    doc.p("- full report: `{s}` (format {s}; per-case runs, profiles, stacks, sources); folded stacks: `{s}/`\n", .{ ctx.json_path, schema, ctx.folded_dir });
    return doc;
}

fn printAgent(arena: std.mem.Allocator, table: *const model.Table, workloads: []const Workload, ctx: *const AgentContext) void {
    var doc = formatAgent(arena, table, workloads, ctx);
    doc.emit();
}

// ---------------------------------------------------------------------------

/// Why this run's times are not to be trusted, when the machine looked busy.
var busy: ?[]const u8 = null;
var busy_measurements: struct { median_relative_time_mad: ?f64 = null, taken_signal_fraction: ?f64 = null, waited_fraction: ?f64 = null } = .{};

/// A busy machine shows as runs whose times vary much more than their
/// instruction counts, and as sampling signals that arrive coalesced
/// because the measured thread waited off the CPU.
fn busyWords(arena: std.mem.Allocator, workloads: []const Workload) ?[]const u8 {
    var spreads: std.ArrayList(f64) = .empty;
    var signals: u64 = 0;
    var ticks: u64 = 0;
    var waited: u64 = 0;
    var wall: u64 = 0;
    for (workloads) |*w| for (w.cases) |*c| {
        if (c.failed != null) continue;
        waited += c.unwind.waited_ns;
        wall += c.cpu_wall_ns;
        if (c.summary[0].median > 0 and c.instances.len == 0) spreads.append(arena, c.summary[0].mad / c.summary[0].median) catch {};
        signals += c.unwind.signals;
        ticks += c.unwind.ticks;
    };
    var reasons: std.ArrayList(u8) = .empty;
    if (spreads.items.len > 0) {
        std.mem.sort(f64, spreads.items, {}, std.sort.asc(f64));
        const median = spreads.items[spreads.items.len / 2];
        if (median > max_spread) {
            busy_measurements.median_relative_time_mad = median;
            reasons.print(arena, "times of the same case vary by {d:.0}% (median over the cases)", .{median * 100}) catch {};
        }
    }
    if (ticks > 1000 and @as(f64, @floatFromInt(signals)) < 0.8 * @as(f64, @floatFromInt(ticks))) {
        busy_measurements.taken_signal_fraction = @as(f64, @floatFromInt(signals)) / @as(f64, @floatFromInt(ticks));
        reasons.print(arena, "{s}only {d:.0}% of the sampling signals sent were taken, so the measured thread was often waiting for a CPU", .{ if (reasons.items.len == 0) "" else "; ", 100 * @as(f64, @floatFromInt(signals)) / @as(f64, @floatFromInt(ticks)) }) catch {};
    }
    // The thread's CPU time is known to a tick of 1/64 s.
    if (wall > std.time.ns_per_s / 2 and waited * 5 > wall) {
        busy_measurements.waited_fraction = @as(f64, @floatFromInt(waited)) / @as(f64, @floatFromInt(wall));
        reasons.print(arena, "{s}the measured thread waited for a CPU {d:.0}% of the time", .{ if (reasons.items.len == 0) "" else "; ", 100 * @as(f64, @floatFromInt(waited)) / @as(f64, @floatFromInt(wall)) }) catch {};
    }
    if (reasons.items.len == 0) return null;
    return std.fmt.allocPrint(arena, "the machine looked busy: {s}; time figures and their growth are unreliable in this run (instructions and allocations are not affected); re-run on a quiet machine to judge time", .{reasons.items}) catch null;
}

// ---------------------------------------------------------------------------
// Cases: decoded from the plan, changed by the command line, ordered.

/// A case from its encoding.
fn caseFrom(arena: std.mem.Allocator, workload: []const u8, bytes: []const u8) Case {
    const params = cases_mod.decode(arena, bytes, "size") catch fail("{s}: a case is not in the platform's binary encoding", .{workload});
    var c: Case = .{
        .label = cases_mod.label(arena, params, true) catch fail("out of memory", .{}),
        .group = cases_mod.label(arena, params, false) catch fail("out of memory", .{}),
        .size = null,
        .bytes = bytes,
        .params = params,
    };
    if (cases_mod.find(params, cases_mod.seed_name)) |p| if (p.value == .int and p.value.int.value >= 0) {
        c.seed = @intCast(@min(p.value.int.value, std.math.maxInt(u64)));
    };
    return c;
}

fn intParam(c: *const Case, name: []const u8) ?u64 {
    const p = cases_mod.find(c.params, name) orelse return null;
    if (p.value != .int or p.value.int.value < 0) return null;
    return @intCast(@min(p.value.int.value, std.math.maxInt(u64)));
}

const SizeParam = struct { name: []const u8, distinct: usize };

/// The size parameters of the cases and how many values each takes. Beside a
/// size of an integer type that varies, a Dec or a float is another
/// parameter, such as a density, though its values here are whole.
fn sizeParams(arena: std.mem.Allocator, cases: []const Case) []const SizeParam {
    var typed: std.ArrayList(SizeParam) = .empty;
    var all: std.ArrayList(SizeParam) = .empty;
    if (cases.len == 0) return &.{};
    var typed_varies = false;
    for (cases[0].params) |p| {
        if (!cases_mod.isSize(p)) continue;
        var seen: std.AutoHashMapUnmanaged(i128, void) = .empty;
        const whole = for (cases) |*c| {
            const q = cases_mod.find(c.params, p.name) orelse continue;
            if (q.value != .int) break false;
            seen.put(arena, q.value.int.value, {}) catch {};
        } else true;
        if (!whole) continue;
        const entry: SizeParam = .{ .name = p.name, .distinct = seen.count() };
        all.append(arena, entry) catch {};
        if (p.value.int.written != .integer) continue;
        typed.append(arena, entry) catch {};
        if (entry.distinct > 1) typed_varies = true;
    }
    return if (typed_varies) typed.items else all.items;
}

/// Why no size of the cases varies.
fn sizesMissing(arena: std.mem.Allocator, cases: []const Case) !SizesFault {
    if (cases.len == 0) return .{ .why = "it has no cases" };
    for (cases[0].params) |p| {
        if (p.value.number() == null or std.mem.eql(u8, p.name, cases_mod.seed_name)) continue;
        for (cases) |*c| {
            const q = cases_mod.find(c.params, p.name) orelse continue;
            if (q.value == .float) return .{ .why = try std.fmt.allocPrint(arena, "sizes must be whole numbers, and {s} is {s} in one case", .{ p.name, try cases_mod.valueText(arena, q.value) }) };
        }
    }
    const params = sizeParams(arena, cases);
    if (params.len > 0) {
        const values = try arena.alloc(f64, cases.len);
        for (cases, values) |*c, *value| value.* = @floatFromInt(intParam(c, params[0].name) orelse 0);
        var fault = (try axisFault(arena, params[0].name, "", false, values)).?;
        // With several to choose from, which one drives the cost is not known.
        if (params.len > 1) fault.advice = "";
        return fault;
    }
    return .{ .why = "its cases have no size", .advice = ". Make each a whole number, or a record with one." };
}

/// The parameter the cases sweep: the size parameter that varies, else the
/// only one. With several that vary, `size` or `n` if one is, else the one
/// with the most values.
fn sweepOf(arena: std.mem.Allocator, cases: []const Case) ?[]const u8 {
    const params = sizeParams(arena, cases);
    if (params.len == 1) return params[0].name;
    var best: ?[]const u8 = null;
    var best_distinct: usize = 1;
    for (params) |p| {
        if (p.distinct < 2) continue;
        if (std.mem.eql(u8, p.name, "size") or std.mem.eql(u8, p.name, "n")) return p.name;
        if (p.distinct > best_distinct) {
            best = p.name;
            best_distinct = p.distinct;
        }
    }
    return best;
}

/// Cases with parameter `param` set to each of `values`: one of each
/// declared case that differs in other parameters, at every value.
fn withValues(arena: std.mem.Allocator, workload: []const u8, cases: []const Case, param: []const u8, values: []const u64) []Case {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList(Case) = .empty;
    for (cases) |*c| {
        const others = cases_mod.labelExcept(arena, c.params, param) catch fail("out of memory", .{});
        if ((seen.getOrPut(arena, others) catch fail("out of memory", .{})).found_existing) continue;
        for (values) |v| {
            const bytes = cases_mod.withValue(arena, c.bytes, c.params, param, v) catch |err| switch (err) {
                error.NoSuchParameter => fail("{s}: its cases have no number named {s} to set", .{ workload, param }),
                error.DoesNotFit => fail("{s}: {d} does not fit in its parameter {s}", .{ workload, v, param }),
                else => fail("out of memory", .{}),
            };
            out.append(arena, caseFrom(arena, workload, bytes)) catch fail("out of memory", .{});
        }
    }
    return out.items;
}

/// The cases of a workload after `--sizes`, `--scale`, `--max-size` and
/// `--where`. A case is a Roc value the host can change (bench_cases.zig),
/// so any size can be run without rebuilding.
fn resize(arena: std.mem.Allocator, w_name: []const u8, declared: []Case, sweep: ?[]const u8, o: *const Options, notes: *std.ArrayList([]const u8)) []Case {
    var cases = declared;
    var from_command_line = false;
    if (o.sizes) |values| {
        const param = sweep orelse fail("{s}: --sizes needs cases with a size; its cases have none to set", .{w_name});
        cases = withValues(arena, w_name, cases, param, values);
        from_command_line = true;
    }
    for (o.named_sizes.items) |ns| {
        if (std.mem.eql(u8, ns.name, w_name)) {
            const param = sweep orelse fail("{s}: --sizes needs cases with a size; its cases have none to set", .{w_name});
            cases = withValues(arena, w_name, cases, param, ns.sizes);
            from_command_line = true;
        } else if (cases.len > 0 and cases_mod.find(cases[0].params, ns.name) != null) {
            cases = withValues(arena, w_name, cases, ns.name, ns.sizes);
            from_command_line = true;
        }
    }
    if (from_command_line) notes.append(arena, "measured at the sizes given on the command line instead of the declared ones") catch {};
    if (o.scale) |f| if (sweep) |param| {
        var scaled: std.ArrayList(Case) = .empty;
        for (cases) |*c| {
            const n = intParam(c, param) orelse continue;
            const v: u64 = @intFromFloat(@max(1, @round(@as(f64, @floatFromInt(n)) * f)));
            const bytes = cases_mod.withValue(arena, c.bytes, c.params, param, v) catch fail("{s}: {d} does not fit in its parameter {s}", .{ w_name, v, param });
            scaled.append(arena, caseFrom(arena, w_name, bytes)) catch fail("out of memory", .{});
        }
        cases = scaled.items;
    };
    if (o.max_size) |m| if (sweep) |param| {
        var kept: std.ArrayList(Case) = .empty;
        for (cases) |c| if ((intParam(&c, param) orelse 0) <= m) kept.append(arena, c) catch fail("out of memory", .{});
        cases = kept.items;
    };
    for (o.where.items) |wh| {
        if (cases.len == 0 or cases_mod.find(cases[0].params, wh.param) == null) continue;
        var kept: std.ArrayList(Case) = .empty;
        for (cases) |c| {
            const p = cases_mod.find(c.params, wh.param) orelse continue;
            const text = cases_mod.valueText(arena, p.value) catch continue;
            const bare = if (text.len >= 2 and text[0] == '"') text[1 .. text.len - 1] else text;
            for (wh.values) |v| if (std.mem.eql(u8, v, bare)) {
                kept.append(arena, c) catch fail("out of memory", .{});
                break;
            };
        }
        cases = kept.items;
    }
    return cases;
}

/// Cases in order: by their other parameters, then by the swept one, then
/// by seed; each case once. "Smallest" and "largest" mean sizes, whatever
/// order they were declared in. Sizes 0 and 1 are measured but cannot enter
/// the fit, which is over the logarithm of the size.
fn arrange(arena: std.mem.Allocator, cases: []Case, sweep: ?[]const u8, notes: *std.ArrayList([]const u8)) []Case {
    for (cases) |*c| {
        c.sweep = if (sweep) |param| intParam(c, param) else null;
        c.size = c.sweep;
    }
    var keys = arena.alloc([]const cases_mod.Param, cases.len) catch fail("out of memory", .{});
    for (cases, 0..) |*c, i| {
        var except: std.ArrayList(cases_mod.Param) = .empty;
        for (c.params) |p| {
            if (std.mem.eql(u8, p.name, cases_mod.seed_name)) continue;
            if (sweep) |param| if (std.mem.eql(u8, p.name, param)) continue;
            except.append(arena, p) catch {};
        }
        keys[i] = except.items;
    }
    const Order = struct { case: Case, key: []const cases_mod.Param };
    const ordered = arena.alloc(Order, cases.len) catch fail("out of memory", .{});
    for (cases, keys, 0..) |c, k, i| ordered[i] = .{ .case = c, .key = k };
    std.mem.sort(Order, ordered, arena, struct {
        fn less(gpa: std.mem.Allocator, a: Order, b: Order) bool {
            const by_key = cases_mod.order(gpa, a.key, b.key);
            if (by_key != .eq) return by_key == .lt;
            if ((a.case.sweep orelse 0) != (b.case.sweep orelse 0)) return (a.case.sweep orelse 0) < (b.case.sweep orelse 0);
            return (a.case.seed orelse 0) < (b.case.seed orelse 0);
        }
    }.less);
    var kept: std.ArrayList(Case) = .empty;
    for (ordered) |o| {
        if (kept.items.len > 0 and std.mem.eql(u8, kept.items[kept.items.len - 1].label, o.case.label)) {
            notes.append(arena, std.fmt.allocPrint(arena, "{s} is declared more than once; it is measured once", .{o.case.label}) catch "") catch {};
            continue;
        }
        kept.append(arena, o.case) catch fail("out of memory", .{});
    }
    var small: std.ArrayList(u8) = .empty;
    for (kept.items) |c| if (c.sweep) |n| if (n <= 1 and c.seed orelse 1 == 1) {
        small.print(arena, "{s}{s}", .{ if (small.items.len == 0) "" else ", ", c.group }) catch {};
    };
    if (small.items.len > 0) notes.append(arena, std.fmt.allocPrint(arena, "{s} is measured but left out of the growth fit, which is over log(size)", .{small.items}) catch "") catch {};
    return kept.items;
}

// ---------------------------------------------------------------------------
// After the runs: instances, sizes and the fit axis.

fn mergeCounts(gpa: std.mem.Allocator, into: *std.AutoArrayHashMapUnmanaged(u32, u64), from: *const std.AutoArrayHashMapUnmanaged(u32, u64)) void {
    for (from.keys(), from.values()) |k, v| {
        const e = into.getOrPut(gpa, k) catch fail("out of memory", .{});
        if (!e.found_existing) e.value_ptr.* = 0;
        e.value_ptr.* += v;
    }
}

/// One case standing for its instances: each metric's summary is over the
/// instances' medians, so its median is the median instance and its spread
/// is the instances' spread; the profiles are the instances' together.
/// One failed instance fails the case: the summaries are then over the
/// others, for the reader alone, and there is no profile. Nothing fits or
/// judges a failed case.
fn aggregate(arena: std.mem.Allocator, gpa: std.mem.Allocator, members: []Case) Case {
    var c: Case = members[0];
    c.label = members[0].group;
    c.seed = null;
    c.instances = members;
    c.cpu_raw = .empty;
    c.alloc_raw = .empty;
    c.rounds = &.{};
    c.cpu_values = &.{};
    c.cpu_ns = 0;
    c.cpu_error = 0;
    c.profile_missing = "";
    c.suite_summary = @splat(null);
    c.failed = null;
    c.unfinished = false;
    var unfinished: usize = 0;
    var ok: usize = 0;
    var failed_text: std.ArrayList(u8) = .empty;
    for (members) |*m| {
        if (m.failed) |why| {
            unfinished += @intFromBool(m.unfinished);
            failed_text.print(arena, "{s}seed {d}: {s}", .{ if (failed_text.items.len == 0) "" else "; ", m.seed orelse 0, why }) catch {};
            continue;
        }
        ok += 1;
    }
    c.unfinished = unfinished > 0 and unfinished == members.len - ok;
    if (ok < members.len) c.failed = std.fmt.allocPrint(arena, "{d} of {d} instances {s}: {s}", .{ members.len - ok, members.len, if (c.unfinished) "were not judged" else "failed", failed_text.items }) catch failed_text.items;
    if (ok == 0) return c;
    c.runs = 0;
    c.start_offset_ms = std.math.maxInt(u64);
    c.minor_page_faults = null;
    c.major_page_faults = null;
    c.warmup_runs = 0;
    c.wall_ns = 0;
    c.measured_ns = 0;
    c.cpu_runs = 0;
    c.cpu_wall_ns = 0;
    c.cpu_samples = 0;
    c.cpu_outside = 0;
    c.cpu_incomplete = 0;
    c.alloc_profile_allocs = 0;
    c.alloc_profile_bytes = 0;
    c.alloc_incomplete = 0;
    c.unwind = .{ .mode = members[0].unwind.mode };
    c.wall_capped = false;
    c.cpu_wall_capped = false;
    var medians = arena.alloc(u64, ok) catch fail("out of memory", .{});
    const scratch = arena.alloc(u64, ok) catch fail("out of memory", .{});
    for (0..metric_count) |mi| {
        var all: std.ArrayList(u64) = .empty;
        var k: usize = 0;
        for (members) |*m| {
            if (m.failed != null) continue;
            medians[k] = @intFromFloat(@round(m.summary[mi].median));
            k += 1;
            all.appendSlice(arena, m.values[mi]) catch {};
        }
        c.summary[mi] = stats.summarize(medians[0..k], scratch);
        c.values[mi] = all.items;
    }
    for (members) |*m| {
        if (m.failed != null) continue;
        c.runs += m.runs;
        c.start_offset_ms = @min(c.start_offset_ms, m.start_offset_ms);
        if (m.minor_page_faults) |n| c.minor_page_faults = (c.minor_page_faults orelse 0) + n;
        if (m.major_page_faults) |n| c.major_page_faults = (c.major_page_faults orelse 0) + n;
        c.warmup_runs += m.warmup_runs;
        c.wall_ns += m.wall_ns;
        c.measured_ns += m.measured_ns;
        c.cpu_runs += m.cpu_runs;
        c.cpu_wall_ns += m.cpu_wall_ns;
        c.cpu_samples += m.cpu_samples;
        c.cpu_outside += m.cpu_outside;
        c.cpu_incomplete += m.cpu_incomplete;
        c.alloc_profile_allocs += m.alloc_profile_allocs;
        c.alloc_profile_bytes += m.alloc_profile_bytes;
        c.alloc_incomplete += m.alloc_incomplete;
        if (c.profile_missing.len == 0) c.profile_missing = m.profile_missing;
        c.wall_capped = c.wall_capped or m.wall_capped;
        c.cpu_wall_capped = c.cpu_wall_capped or m.cpu_wall_capped;
        c.interval_us = m.interval_us;
        inline for (unwind_fields) |f| {
            if (comptime std.mem.eql(u8, f, "max_depth") or std.mem.eql(u8, f, "max_stack_bytes")) {
                @field(c.unwind, f) = @max(@field(c.unwind, f), @field(m.unwind, f));
            } else @field(c.unwind, f) += @field(m.unwind, f);
        }
        if (c.failed != null) continue;
        mergeCounts(gpa, &c.cpu_raw, &m.cpu_raw);
        for (m.alloc_raw.keys(), m.alloc_raw.values()) |key, v| {
            const e = c.alloc_raw.getOrPut(gpa, key) catch fail("out of memory", .{});
            if (!e.found_existing) e.value_ptr.* = @splat(0);
            for (e.value_ptr, v) |*total, metric| total.* += metric;
        }
    }
    if (c.failed == null) {
        const times = arena.alloc(f64, members.len) catch fail("out of memory", .{});
        for (times, members) |*t, *m| t.* = m.cpu_ns;
        std.mem.sort(f64, times, {}, std.sort.asc(f64));
        c.cpu_ns = (times[times.len / 2] + times[(times.len - 1) / 2]) / 2;
        c.cpu_error = if (times[0] > 0) 1.2533 * stats.spreadOf(times) / @sqrt(@as(f64, @floatFromInt(times.len))) else 0;
        for (members) |*m| c.cpu_error = @max(c.cpu_error, m.cpu_error / @sqrt(@as(f64, @floatFromInt(times.len))));
    }
    // Sizes: the median instance's, per size.
    if (members[0].sizes.len > 0) {
        var sizes = arena.alloc(cases_mod.Param, members[0].sizes.len) catch fail("out of memory", .{});
        for (members[0].sizes, 0..) |p, i| {
            var vs: std.ArrayList(f64) = .empty;
            for (members) |*m| if (m.failed == null) if (cases_mod.find(m.sizes, p.name)) |q| if (q.value.number()) |v| vs.append(arena, v) catch {};
            std.mem.sort(f64, vs.items, {}, std.sort.asc(f64));
            sizes[i] = p;
            if (vs.items.len > 0) sizes[i].value = .{ .float = vs.items[vs.items.len / 2] };
        }
        c.sizes = sizes;
    }
    return c;
}

/// Group instances into one case each and settle the fit axis.
fn settleCases(arena: std.mem.Allocator, gpa: std.mem.Allocator, w: *Workload) void {
    for (w.cases) |*c| {
        if (c.size_bytes.len == 0) continue;
        const bare: []const u8 = if (w.plan.measure == .output) "output size" else "input size";
        c.sizes = cases_mod.decode(arena, c.size_bytes, bare) catch fail("{s}: the sizes `measure` reported are not in the platform's binary encoding", .{w.name});
    }
    // Instances: consecutive cases that share a group (arrange sorted them).
    var grouped: std.ArrayList(Case) = .empty;
    var i: usize = 0;
    while (i < w.cases.len) {
        var j = i + 1;
        while (j < w.cases.len and w.cases[i].seed != null and std.mem.eql(u8, w.cases[j].group, w.cases[i].group)) j += 1;
        if (j - i > 1) {
            grouped.append(arena, aggregate(arena, gpa, w.cases[i..j])) catch fail("out of memory", .{});
            w.instances = @max(w.instances, j - i);
        } else grouped.append(arena, w.cases[i]) catch fail("out of memory", .{});
        i = j;
    }
    w.cases = grouped.items;
    // The fit axis.
    if (w.plan.measure != .case) {
        for (w.cases) |c| if (c.sizes.len > 0) {
            for (c.sizes) |p| if (p.value.number() != null) {
                w.axis = p.name;
                break;
            };
            break;
        };
        for (w.cases) |*c| {
            c.size = null;
            if (cases_mod.find(c.sizes, w.axis)) |p| if (p.value.number()) |v| if (v >= 0) {
                c.size = @intFromFloat(@round(v));
            };
        }
    } else if (w.sweep) |param| {
        w.axis = param;
        // A grid: the fit holds the other size parameters at their most
        // common values.
        const fixed = commonSlice(arena, w.cases, param);
        for (w.cases, 0..) |*c, k| c.in_fit = fixed[k];
    }
    std.mem.sort(Case, w.cases, {}, struct {
        fn less(_: void, a: Case, b: Case) bool {
            if (a.in_fit != b.in_fit) return a.in_fit;
            return (a.size orelse 0) < (b.size orelse 0);
        }
    }.less);
}

/// Which cases share the most common values of every size parameter other
/// than `param` (the seed aside): the slice a fit along `param` uses.
fn commonSlice(arena: std.mem.Allocator, cases: []const Case, param: []const u8) []bool {
    const keys = arena.alloc([]const u8, cases.len) catch fail("out of memory", .{});
    var counts: std.StringHashMapUnmanaged(usize) = .empty;
    for (cases, 0..) |*c, k| {
        var others: std.ArrayList(cases_mod.Param) = .empty;
        for (c.params) |p| {
            if (p.value.number() == null or std.mem.eql(u8, p.name, cases_mod.seed_name) or std.mem.eql(u8, p.name, param)) continue;
            others.append(arena, p) catch {};
        }
        keys[k] = cases_mod.label(arena, others.items, true) catch "";
        const e = counts.getOrPut(arena, keys[k]) catch fail("out of memory", .{});
        if (!e.found_existing) e.value_ptr.* = 0;
        e.value_ptr.* += 1;
    }
    var best: []const u8 = "";
    var best_count: usize = 0;
    for (keys) |k| {
        const n = counts.get(k) orelse 0;
        if (n > best_count) {
            best = k;
            best_count = n;
        }
    }
    const out = arena.alloc(bool, cases.len) catch fail("out of memory", .{});
    for (keys, 0..) |k, idx| out[idx] = std.mem.eql(u8, k, best);
    return out;
}

/// What a growth takes, in words. It names the numbers of `stats.enoughSizes`.
const sizes_needed = std.fmt.comptimePrint("measuring how a cost grows takes at least {d}, the largest at least {d} times the smallest", .{ stats.min_sizes, stats.min_span });

/// Why sizes show no growth, as a sentence without its first capital and its
/// end, and the sentence that says what to declare instead, if that is known.
const SizesFault = struct {
    why: []const u8,
    advice: []const u8 = "",

    /// `why` begins a sentence of its own.
    fn sentences(f: SizesFault, arena: std.mem.Allocator) ![]const u8 {
        const text = try std.fmt.allocPrint(arena, "{s}.{s}", .{ f.why, if (f.advice.len > 0) f.advice[1..] else "" });
        text[0] = std.ascii.toUpper(text[0]);
        return text;
    }
};

/// Why the sizes `values`, one for each case, show no growth; null when they
/// can. `at` holds the other parameters of the cases.
fn axisFault(arena: std.mem.Allocator, name: []const u8, at: []const u8, measured: bool, values: []const f64) !?SizesFault {
    if (stats.enoughSizes(values)) return null;
    const sorted = try arena.dupe(f64, values);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    var distinct: usize = 0;
    for (sorted) |value| if (distinct == 0 or sorted[distinct - 1] != value) {
        sorted[distinct] = value;
        distinct += 1;
    };
    const different = sorted[0..distinct];
    var small = false;
    var list: std.ArrayList(u8) = .empty;
    for (different, 0..) |value, i| {
        small = small or value <= 1;
        // A long list is cut: its ends say how far apart the sizes are.
        if (different.len > 8 and i >= 4 and i + 1 < different.len) {
            if (i == 4) try list.appendSlice(arena, ", ...");
            continue;
        }
        try list.print(arena, "{s}{d}", .{ if (i == 0) "" else ", ", value });
    }
    const plain = std.mem.eql(u8, name, "size");
    const has = if (different.len == 1 and values.len > 1)
        try std.fmt.allocPrint(arena, "every case has the same {s}, {s}", .{ name, list.items })
    else if (plain)
        try std.fmt.allocPrint(arena, "it has {d} size{s} ({s})", .{ different.len, if (different.len == 1) "" else "s", list.items })
    else
        try std.fmt.allocPrint(arena, "it has {d} value{s} of {s} ({s}{s}{s})", .{ different.len, if (different.len == 1) "" else "s", name, list.items, if (at.len > 0) " at " else "", at });
    const why = try std.fmt.allocPrint(arena, "{s}, and {s}{s}", .{ has, sizes_needed, if (small) ", not counting those up to 1" else "" });
    // What `measure` reports follows from the input, not from a number to type.
    if (measured or different.len == 0) return .{ .why = why };
    const most = different[different.len - 1];
    if (most <= 1 or most > 1 << 53) return .{ .why = why };
    const sizes = suggestedSizes(@intFromFloat(most));
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, if (plain) ". Try [" else try std.fmt.allocPrint(arena, ". Try these values of {s}: [", .{name}));
    for (sizes, 0..) |size, i| try text.print(arena, "{s}{d}", .{ if (i == 0) "" else ", ", size });
    try text.appendSlice(arena, "].");
    return .{ .why = why, .advice = text.items };
}

/// Sizes to declare in place of too few, up to the largest declared one, so
/// that the bench takes no longer than its author allowed. There is one more
/// than a fit needs, because a limit on time needs it.
fn suggestedSizes(largest: u64) [growth_limit.time_sizes]u64 {
    var sizes: [growth_limit.time_sizes]u64 = undefined;
    const steps = sizes.len - 1;
    // Whole numbers below this are too few to choose from.
    const most = @max(largest, 8);
    if (most >> steps > 1) {
        for (&sizes, 0..) |*size, i| size.* = most >> @intCast(steps - i);
    } else {
        const least = most / stats.min_span;
        for (&sizes, 0..) |*size, i| size.* = least + (most - least) * i / steps;
    }
    return sizes;
}

/// Why no axis of the workload shows a growth, whatever is measured: the fault
/// of its first axis. A workload with one axis that does can still be found
/// over its limit, so it has no fault.
fn sizesFault(arena: std.mem.Allocator, w: *const Workload) !?SizesFault {
    if (w.kind != .workload) return null;
    if (w.cases.len == 0) return try sizesMissing(arena, w.cases);
    // The instances of a case are one case.
    var cases: std.ArrayList(Case) = .empty;
    for (w.cases) |c| {
        // Its sizes are not known.
        if (w.plan.measure != .case and c.failed != null) return null;
        if (c.seed != null and cases.items.len > 0 and std.mem.eql(u8, cases.items[cases.items.len - 1].group, c.group)) continue;
        try cases.append(arena, c);
    }
    var first: ?SizesFault = null;
    for (try axisNames(arena, w)) |name| {
        const axis = try axisValues(arena, w, cases.items, name);
        const fault = try axisFault(arena, name, axis.at, w.plan.measure != .case, axis.values) orelse return null;
        if (first == null or std.mem.eql(u8, name, w.axis)) first = fault;
    }
    if (first) |fault| return fault;
    if (w.plan.measure != .case) return .{ .why = "`measure` gave no number to use as a size" };
    return try sizesMissing(arena, cases.items);
}

/// The names of the axes: each size `measure` reports, or each size parameter
/// that varies.
fn axisNames(arena: std.mem.Allocator, w: *const Workload) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    if (w.plan.measure != .case) {
        for (w.cases) |c| if (c.sizes.len > 0) {
            for (c.sizes) |p| if (p.value.number() != null) try names.append(arena, p.name);
            break;
        };
    } else for (sizeParams(arena, w.cases)) |p| if (p.distinct > 1) try names.append(arena, p.name);
    return names.items;
}

const AxisValues = struct {
    /// The size of each case, 0 when it has none or is off the slice.
    sizes: []f64,
    /// Those of the cases that have one.
    values: []const f64,
    /// The other size parameters of the slice.
    at: []const u8,
};

fn axisValues(arena: std.mem.Allocator, w: *const Workload, cases: []const Case, name: []const u8) !AxisValues {
    const sizes = try arena.alloc(f64, cases.len);
    var values: std.ArrayList(f64) = .empty;
    const slice: []const bool = if (w.plan.measure == .case) commonSlice(arena, cases, name) else &.{};
    var at: []const u8 = "";
    for (cases, sizes, 0..) |*c, *size, i| {
        size.* = 0;
        if (w.plan.measure != .case) {
            const p = cases_mod.find(c.sizes, name) orelse continue;
            size.* = p.value.number() orelse continue;
        } else {
            if (!slice[i]) continue;
            size.* = @floatFromInt(intParam(c, name) orelse 0);
            if (at.len == 0) {
                var others: std.ArrayList(cases_mod.Param) = .empty;
                for (c.params) |p| if (p.value.number() != null and !std.mem.eql(u8, p.name, cases_mod.seed_name) and !std.mem.eql(u8, p.name, name)) try others.append(arena, p);
                if (others.items.len > 0) at = try cases_mod.label(arena, others.items, true);
            }
        }
        try values.append(arena, size.*);
    }
    return .{ .sizes = sizes, .values = values.items, .at = at };
}

/// Why costs have no fit against sizes that show a growth: too few of them
/// were measured.
fn noFit(arena: std.mem.Allocator, sizes: []const f64, costs: []const f64, cases: []const Case, m: usize) ![]const u8 {
    var failed: usize = 0;
    var free: usize = 0;
    var ran: std.ArrayList(f64) = .empty;
    for (sizes, costs, cases) |size, cost, *c| {
        if (c.failed != null) failed += 1 else if (size > 1) {
            free += @intFromBool(cost <= 0);
            try ran.append(arena, size);
        }
    }
    if (free > 0 and stats.enoughSizes(ran.items)) {
        if (m == 0) return std.fmt.allocPrint(arena, "a run is shorter than one tick of the {d:.0} ns clock at {d} of its sizes, and too few sizes are left: {s}", .{ clock_tick_ns, free, longer_runs });
        return std.fmt.allocPrint(arena, "a run costs no more than an empty one at {d} of its sizes, and too few sizes are left: {s}", .{ free, longer_runs });
    }
    if (failed > 0) return std.fmt.allocPrint(arena, "{d} of its cases gave no measurements, and too few are left: " ++ sizes_needed, .{failed});
    return "too few of its sizes were measured: " ++ sizes_needed;
}

/// What to do about runs too short to measure.
const longer_runs = "give it larger sizes, or have `run` do the work many times";

/// The headline cost against every axis: each size `measure` reports, or
/// each size parameter of the cases with the others held at their most
/// common values.
fn axisGrowths(arena: std.mem.Allocator, w: *Workload) !void {
    const m = metricIndex(headlineName());
    const too_short = if (m == 0) try timesTooShort(arena, w.cases) else null;
    for (try axisNames(arena, w)) |name| {
        const axis = try axisValues(arena, w, w.cases, name);
        const costs = try arena.alloc(f64, w.cases.len);
        const noise = try arena.alloc(f64, w.cases.len);
        for (w.cases, costs, noise) |*c, *cost, *error_of| {
            cost.* = if (c.failed != null) 0 else if (m == 0) c.cpu_ns else c.summary[m].median;
            error_of.* = caseNoise(c, m);
        }
        const fault = if (w.plan.measure != .case and anyFailed(w.cases)) null else try axisFault(arena, name, axis.at, w.plan.measure != .case, axis.values);
        const fit = if (too_short != null) null else stats.fitWithNoise(axis.sizes, costs, noise);
        try w.axes.append(arena, .{
            .name = name,
            .source = @tagName(w.plan.measure),
            .at = axis.at,
            .fit = fit,
            .times = if (m == 0) .{ .sizes = axis.sizes, .costs = costs } else null,
            .reason = if (fit != null) "" else if (fault) |f| f.why else too_short orelse try noFit(arena, axis.sizes, costs, w.cases, m),
        });
    }
}

fn anyFailed(cases: []const Case) bool {
    return for (cases) |*c| {
        if (c.failed != null) break true;
    } else false;
}

// ---------------------------------------------------------------------------
// The declared max_growth: a ceiling, judged only beyond doubt.

/// The named ceiling a growth comfortably meets, when it is tighter than
/// the declared one: what `max_growth` could be tightened to.
fn tighterCeiling(g: stats.Growth, c: Ceiling) ?Shape {
    if (g.low != g.high or g.step_to > 0) return null;
    const s: Shape = switch (g.high) {
        .constant => .constant,
        .logarithmic => .logarithmic,
        .linear => .linear,
        .n_log_n => .n_log_n,
        .quadratic => .quadratic,
        .cubic => .cubic,
        else => return null,
    };
    if (c.shape == .power) return if (growth_limit.shapeRank(s) < 3.5 and c.power > 1.05) s else null;
    return if (growth_limit.shapeRank(s) < growth_limit.shapeRank(c.shape)) s else null;
}

const AxisVerdict = union(enum) {
    within,
    over,
    /// Why neither is beyond doubt, and the exponent from which growth is
    /// ruled out.
    unjudged: struct { why: []const u8, ruled_out: ?f64 = null },
};

/// Said of a limit when no growth is.
const nothing_ruled_out = "these measurements cannot rule out any growth rate";

/// Whether the headline cost keeps limit `c` along axis `a`. Everything that
/// can fail a program for its growth asks this.
fn judgeAxis(arena: std.mem.Allocator, w: *const Workload, a: *const AxisGrowth, c: Ceiling) !AxisVerdict {
    const open = struct {
        fn open(gpa: std.mem.Allocator, why: []const u8) !AxisVerdict {
            return .{ .unjudged = .{ .why = try std.fmt.allocPrint(gpa, "{s}; {s}", .{ why, nothing_ruled_out }) } };
        }
    }.open;
    const g = a.fit orelse return open(arena, a.reason);
    if (g.step_to > 0 or g.low == .irregular) return open(arena, try shapeWords(arena, g));
    // The spread of the headline runs settles no shape. A time has its own
    // error, between rounds, in the fit.
    if (a.times == null and std.mem.eql(u8, a.name, w.axis)) if (headlineRow(w)) |row| {
        if (row.unsettled()) return open(arena, growthLine(arena, row));
    };
    if (a.times != null and session.instrumented) return open(arena, "a --fuzz build distorts time; build without --fuzz");
    const ruled_out = growth_limit.ruledOut(g);
    const fits = if (ruled_out) |power|
        try std.fmt.allocPrint(arena, "{s}, and growth of n^{d:.1} or more is ruled out at these sizes", .{ try shapeWords(arena, g), power })
    else
        try std.fmt.allocPrint(arena, "{s}, and {s}", .{ try shapeWords(arena, g), nothing_ruled_out });
    return switch (growth_limit.judge(g, c, a.times)) {
        .within => .within,
        .over => .over,
        .few_sizes => .{ .unjudged = .{ .ruled_out = ruled_out, .why = try std.fmt.allocPrint(arena, "{s}, but {d} sizes are too few to find a time over its limit: add a fifth size, because this machine has no hardware counters", .{ fits, g.points }) } },
        .unsettled => .{ .unjudged = .{ .ruled_out = ruled_out, .why = try std.fmt.allocPrint(arena, "{s}, so the measured sizes do not settle it; {s}", .{ fits, if (a.times == null) "more sizes or a wider range may" else "more sizes, a wider range or a quieter machine may, and so may a system with hardware counters, where instructions are judged and not time" }) } },
    };
}

/// The growth of a workload against the limit it declares, or `Linear`: what
/// `--fail-on=super-linear` asks. Call after `judgeCeiling`.
fn judgeSuperLinear(arena: std.mem.Allocator, w: *Workload) !void {
    if (w.kind != .workload) return;
    const c: Ceiling = w.plan.max_growth orelse .{ .shape = .linear };
    // Requested bytes are a count, and repeat exactly. Below n^1.3 they are
    // what a list that doubles its capacity asks for.
    if (growthOf(w, "alloc_bytes")) |bytes| {
        if (bytes.step_to == 0 and bytes.low != .irregular and bytes.power >= 1.3 and growth_limit.judge(bytes, c, null) == .over) {
            w.super_linear.over = try std.fmt.allocPrint(arena, "requested bytes grow {s} against {s}", .{ try growPhrase(arena, bytes, null), w.axis });
        }
    }
    if (w.plan.max_growth != null) {
        if (w.ceiling.over) w.super_linear.over = w.ceiling.note;
        if (!w.ceiling.judged) w.super_linear.unjudged = w.ceiling.note;
        return;
    }
    if (w.axes.items.len == 0) w.super_linear.unjudged = if (w.sizes_fault) |fault| fault.why else no_measured_size;
    for (w.axes.items) |*a| switch (try judgeAxis(arena, w, a, c)) {
        .within => {},
        .over => w.super_linear.over = try std.fmt.allocPrint(arena, "{s} grow {s} against {s}", .{ judgedName(), try growPhrase(arena, a.fit.?, null), a.name }),
        .unjudged => |open| w.super_linear.unjudged = try std.fmt.allocPrint(arena, "{s}: {s}", .{ a.name, open.why }),
    };
}

/// What `--fail-on=super-linear` found, in words: nothing, one line for each
/// workload that fails and for each that could not be judged.
fn superLinearLines(arena: std.mem.Allocator, workloads: []const Workload) []const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (workloads) |*w| {
        const s = w.super_linear;
        if (s.over.len > 0) {
            text.print(arena, "--fail-on=super-linear: {s}: {s}: exit 1\n", .{ w.name, s.over }) catch {};
        } else if (s.unjudged.len > 0) text.print(arena, "--fail-on=super-linear: {s} is NOT JUDGED, and does not fail: {s}\n", .{ w.name, s.unjudged }) catch {};
    }
    return text.items;
}

fn judgeCeiling(arena: std.mem.Allocator, w: *Workload) !void {
    const c = w.plan.max_growth orelse return;
    var unjudged: std.ArrayList(u8) = .empty;
    var tighter: ?Shape = null;
    var bounded = true;
    for (w.axes.items) |*a| {
        const verdict = try judgeAxis(arena, w, a, c);
        if (verdict == .unjudged) {
            a.unjudged = verdict.unjudged.why;
            a.ruled_out = verdict.unjudged.ruled_out;
            if (a.ruled_out) |power| w.ceiling.ruled_out = @max(power, w.ceiling.ruled_out orelse 0) else bounded = false;
            try unjudged.print(arena, "{s}{s}: {s}", .{ if (unjudged.items.len == 0) "" else "; ", a.name, a.unjudged });
            continue;
        }
        const g = a.fit.?;
        const over = verdict == .over;
        a.judged = true;
        if (over) {
            a.over = true;
            if (!w.ceiling.over) {
                w.ceiling.over = true;
                w.ceiling.axis = a.name;
                w.ceiling.growth = g;
            }
        } else if (tighterCeiling(g, c)) |s| {
            if (tighter == null or growth_limit.shapeRank(s) > growth_limit.shapeRank(tighter.?)) tighter = s;
        } else tighter = .exponential;
    }
    // One axis over its limit settles the question. Keeping the limit takes
    // every axis.
    w.ceiling.judged = w.ceiling.over or (w.axes.items.len > 0 and unjudged.items.len == 0);
    if (w.ceiling.judged or !bounded) w.ceiling.ruled_out = null;
    // Growth within the declared ceiling is what the author expects: not a
    // finding of its own.
    if (w.ceiling.judged and !w.ceiling.over) for (w.ranked.items) |*f| {
        if (f.growth != null and std.mem.eql(u8, f.metric, headlineName())) f.severity = .info;
    };
    if (!w.ceiling.judged) {
        if (w.sizes_fault != null and !w.sizes_replaced) {
            w.ceiling.never = true;
            w.ceiling.note = try cannotBeChecked(arena, w);
        } else {
            const why = if (unjudged.items.len > 0) unjudged.items else try std.fmt.allocPrint(arena, "{s}; {s}", .{ if (w.sizes_fault) |fault| fault.why else no_measured_size, nothing_ruled_out });
            w.ceiling.note = try std.fmt.allocPrint(arena, "max_growth {s} is not judged: {s}", .{ c.words(arena), why });
        }
    } else if (w.ceiling.over) {
        w.ceiling.note = try std.fmt.allocPrint(arena, "over max_growth {s}: {s} grow {s} against {s}", .{ c.words(arena), judgedName(), try growPhrase(arena, w.ceiling.growth.?, null), w.ceiling.axis });
    } else if (tighter != null and tighter.? != .exponential) {
        const s = tighter.?;
        w.ceiling.note = try std.fmt.allocPrint(arena, "within max_growth {s}, and it grows no faster than {s}: max_growth could be {s}", .{ c.words(arena), s.roc(), s.roc() });
    } else {
        var kept: std.ArrayList(u8) = .empty;
        for (w.axes.items) |a| try kept.print(arena, "{s}{s} against {s}", .{ if (kept.items.len == 0) "" else ", and ", try growPhrase(arena, a.fit.?, null), a.name });
        w.ceiling.note = try std.fmt.allocPrint(arena, "within max_growth {s}: {s} grow {s}", .{ c.words(arena), judgedName(), kept.items });
    }
    if (w.ceiling.over) {
        const g = w.ceiling.growth.?;
        // Along the fit axis the ceiling finding replaces the growth
        // finding, and takes its blame.
        var blame: []const Blamed = &.{};
        if (std.mem.eql(u8, w.ceiling.axis, w.axis)) for (w.ranked.items, 0..) |f, i| if (f.growth != null and !f.ceiling and std.mem.eql(u8, f.metric, headlineName())) {
            blame = f.blame;
            _ = w.ranked.orderedRemove(i);
            break;
        };
        try w.ranked.append(arena, .{
            .text = try std.fmt.allocPrint(arena, "{s} grow {s} against {s}, faster than the declared max_growth {s}{s}{s}", .{ judgedName(), try growPhrase(arena, g, null), w.ceiling.axis, c.words(arena), if (blame.len > 0) "; carried by " else "", if (blame.len > 0) try blameWords(arena, blame, true) else "" }),
            .severity = .major,
            .score = 1000 + scoreOf(g, &.{}),
            .metric = headlineName(),
            .growth = g,
            .profile = .cpu,
            .blame = blame,
            .ceiling = true,
        });
    }
}

const no_measured_size = "no case gave a size to fit against";

/// Said of a declared limit that the declared sizes leave open for good. It is
/// known before anything is measured, unless `measure` gives the sizes.
fn cannotBeChecked(arena: std.mem.Allocator, w: *const Workload) ![]const u8 {
    return std.fmt.allocPrint(arena, "max_growth {s} cannot be checked. {s}", .{ w.plan.max_growth.?.words(arena), try w.sizes_fault.?.sentences(arena) });
}

/// Why `bench` exits with 1 on a limit that cannot be checked.
const benchmark_fault = "that is a fault in the benchmark, not in the code it measures";

/// How the declared limits ended, in one line. Empty without one.
fn limitWords(arena: std.mem.Allocator, workloads: []const Workload) []const u8 {
    var tally: growth_limit.Tally = .{};
    for (workloads) |*w| if (w.plan.max_growth != null) tally.add(w.ceiling.judged, w.ceiling.over, w.ceiling.ruled_out);
    return if (tally.declared == 0) "" else tally.words(arena) catch "";
}

/// The cases that failed, without those that were not judged.
fn failures(workloads: []const Workload) usize {
    var count: usize = 0;
    for (workloads) |w| for (w.cases) |c| {
        count += @intFromBool(c.failed != null and !c.unfinished);
    };
    return count;
}

/// Whether a cost grows faster than it may: over its declared `max_growth`, or
/// super-linear where `--fail-on=super-linear` asks.
fn grewTooFast(workloads: []const Workload, o: *const Options) bool {
    return for (workloads) |*w| {
        if (o.fail_on.max_growth and w.ceiling.over) break true;
        if (o.fail_on.super_linear and w.super_linear.over.len > 0) break true;
    } else false;
}

/// 1 for a case that failed or was not judged, a cost that grows too fast, or a
/// declared `max_growth` that its sizes can never check; else 0. A limit that
/// the measurements left open is no reason to fail.
fn exitCode(workloads: []const Workload, failed: usize, o: *const Options) u8 {
    if (failed > 0 or grewTooFast(workloads, o)) return 1;
    for (workloads) |*w| if (o.fail_on.max_growth and w.ceiling.never) return 1;
    return 0;
}

/// `bench --list`: every workload with its cases, then exit.
fn listWorkloads(arena: std.mem.Allocator, workloads: []const Workload, skipped: []const []const u8) noreturn {
    var out: Out = .{ .arena = arena };
    for (workloads) |*w| {
        out.p("{s}  ({s}, {d} case{s}", .{ w.name, @tagName(w.kind), w.cases.len, if (w.cases.len == 1) "" else "s" });
        if (w.sweep) |param| out.p("; sweeps {s}", .{param});
        switch (w.plan.measure) {
            .case => {},
            .input => out.p("; fitted against the sizes measure reads from the input", .{}),
            .output => out.p("; fitted against the sizes measure reads from the output", .{}),
        }
        if (w.plan.max_growth) |c| out.p("; max_growth {s}", .{c.words(arena)});
        out.p(")\n", .{});
        if (w.plan.max_growth != null and w.sizes_fault != null and !w.sizes_replaced) out.p("  {s}\n", .{cannotBeChecked(arena, w) catch "max_growth cannot be checked"});
        if (w.kind == .workload) for (w.cases) |c| out.p("  {s}\n", .{c.label});
    }
    for (skipped) |n| out.p("{s}\n", .{n});
    writeFd(1, out.buf.items);
    std.c._exit(0);
}

fn headlineRow(w: *const Workload) ?GrowthRow {
    for (w.growth.items) |g| if (std.mem.eql(u8, g.metric, headlineName())) return g;
    return null;
}

/// How much the machine's speed changed from the first round of a sweep to
/// the last: the mean change over the cases, or 0 when that is within three
/// standard errors.
fn driftOf(arena: std.mem.Allocator, cases: []const Case) !?f64 {
    const changes = try arena.alloc(f64, cases.len);
    var n: usize = 0;
    for (cases) |c| {
        if (c.failed != null or c.rounds.len < 2 or c.rounds[0].cpu_ns < 1000) continue;
        changes[n] = c.rounds[c.rounds.len - 1].cpu_ns / c.rounds[0].cpu_ns;
        if (changes[n] > 0) n += 1;
    }
    if (n < 3) return null;
    var mean: f64 = 0;
    for (changes[0..n]) |x| mean += @log(x) / @as(f64, @floatFromInt(n));
    const stderr_of_mean = stats.spreadOf(changes[0..n]) / @sqrt(@as(f64, @floatFromInt(n)));
    return if (@abs(mean) > 3 * stderr_of_mean) @exp(mean) - 1 else 0;
}

test "a machine that looked busy is reported, with every reason, and its times are not judged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = .{ busy, busy_measurements };
    defer busy, busy_measurements = before;
    const time: GrowthRow = .{ .metric = "ns", .fit = undefined };
    for ([_]struct { spread: f64, signals: u64, waited_ns: u64, says: []const u8 }{
        .{ .spread = 0.02, .signals = 2000, .waited_ns = 0, .says = "" },
        .{ .spread = 0.3, .signals = 2000, .waited_ns = 0, .says = "times of the same case vary by 30%" },
        .{ .spread = 0.02, .signals = 1000, .waited_ns = 0, .says = "only 50% of the sampling signals sent were taken" },
        .{ .spread = 0.02, .signals = 2000, .waited_ns = 500_000_000, .says = "waited for a CPU 50% of the time" },
    }) |made_up| {
        var cases = [_]Case{.{ .label = "", .size = 1, .bytes = &.{}, .cpu_wall_ns = std.time.ns_per_s }};
        cases[0].summary[0] = .{ .median = 1000, .mad = 1000 * made_up.spread };
        cases[0].unwind = .{ .signals = made_up.signals, .ticks = 2000, .waited_ns = made_up.waited_ns };
        busy = busyWords(arena, &.{.{ .index = 0, .name = "w", .kind = .workload, .cases = &cases }});
        try std.testing.expectEqual(made_up.says.len > 0, busy != null);
        try std.testing.expectEqual(made_up.says.len > 0, time.unsettled());
        if (busy) |words| try std.testing.expect(std.mem.indexOf(u8, words, made_up.says) != null);
    }
}

test "a change of speed is reported only beyond its own error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { [4]f64, f64 }{
        .{ .{ 1.10, 1.11, 1.09, 1.10 }, 0.1 },
        .{ .{ 1.20, 0.95, 1.12, 0.98 }, 0 },
        .{ .{ 1, 1, 1, 1 }, 0 },
    }) |case| {
        const changes, const expected = case;
        var cases: [4]Case = undefined;
        for (&cases, changes, 1..) |*c, change, i| {
            const first: f64 = 1e6 * @as(f64, @floatFromInt(i));
            c.* = .{ .label = "", .size = i, .bytes = &.{}, .rounds = try arena.dupe(Round, &.{ .{ .start_ms = 0, .runs = 9, .cpu_ns = first }, .{ .start_ms = 9, .runs = 9, .cpu_ns = first * change } }) };
        }
        try std.testing.expectApproxEqAbs(expected, (try driftOf(arena, &cases)).?, 0.005);
        try std.testing.expectEqual(null, try driftOf(arena, cases[0..2]));
    }
}

pub fn run(argc: usize, argv: [*][*:0]u8, adapter: Host) noreturn {
    clock_tick_ns = profile_command.clockTickNs() orelse 1;
    host = adapter;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const arena = arena_state.allocator();
    const gpa = std.heap.c_allocator;
    if (native.windows and argc == 3 and std.mem.eql(u8, std.mem.span(argv[2]), "__windows_case")) {
        windowsWorker(arena, gpa) catch |err| fail("{s}", .{@errorName(err)});
    }
    const o = parse(arena, argc, argv) catch |err| fail("{s}", .{@errorName(err)});

    // The workloads to run, and the ones that cannot be.
    var workloads: std.ArrayList(Workload) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    var skipped_names: std.ArrayList([]const u8) = .empty;
    const count = host.target_count();
    var any_bench = false;
    var all_names: std.ArrayList([]const u8) = .empty;
    for (0..@intCast(count)) |i| {
        const index: u64 = @intCast(i);
        const kind = host.kind(index) orelse continue;
        any_bench = true;
        const name = host.name(arena, index);
        all_names.append(arena, name) catch fail("out of memory", .{});
        suite_names = all_names.items;
        if (o.names.items.len > 0) {
            var wanted = false;
            for (o.names.items) |n| if (std.mem.eql(u8, n, name)) {
                wanted = true;
            };
            if (!wanted) continue;
        }
        const plan = host.plan(arena, index);
        var cases: []Case = &.{};
        var sweep: ?[]const u8 = null;
        var wnotes: std.ArrayList([]const u8) = .empty;
        if (kind == .workload) {
            cases = arena.alloc(Case, plan.cases.len) catch fail("out of memory", .{});
            for (plan.cases, 0..) |bytes, k| cases[k] = caseFrom(arena, name, bytes);
            sweep = sweepOf(arena, cases);
            cases = resize(arena, name, cases, sweep, &o, &wnotes);
            cases = arrange(arena, cases, sweep, &wnotes);
        } else {
            cases = arena.alloc(Case, 1) catch fail("out of memory", .{});
            cases[0] = .{ .label = "scenario", .group = "scenario", .size = null, .bytes = &.{} };
            if (o.sizes != null) wnotes.append(arena, "--sizes does not apply: a scenario has one fixed case") catch {};
        }
        if (cases.len == 0 and !limitWithoutCases(kind, plan, &o)) {
            skipped.append(arena, std.fmt.allocPrint(arena, "{s}: not measured: it has no cases{s}", .{ name, if (o.max_size != null or o.where.items.len > 0) " that --max-size and --where keep" else "" }) catch "") catch {};
            skipped_names.append(arena, name) catch {};
            continue;
        }
        workloads.append(arena, .{ .index = index, .name = name, .kind = kind, .cases = cases, .notes = wnotes, .plan = plan, .sweep = sweep, .axis = sweep orelse "size", .sizes_replaced = o.replacesSizes() }) catch fail("out of memory", .{});
    }
    if (!any_bench) fail("this executable declares no Bench workloads (see Bench.workload and Bench.scenario)", .{});
    for (o.names.items) |n| {
        var found = false;
        for (workloads.items) |w| if (std.mem.eql(u8, w.name, n)) {
            found = true;
        };
        for (skipped_names.items) |w| if (std.mem.eql(u8, w, n)) {
            found = true;
        };
        if (!found) fail("no Bench workload named {s}", .{n});
    }
    for (o.named_sizes.items) |ns| {
        const found = for (workloads.items) |w| {
            if (std.mem.eql(u8, w.name, ns.name)) break true;
            if (w.plan.cases.len > 0 and cases_mod.find(caseFrom(arena, w.name, w.plan.cases[0]).params, ns.name) != null) break true;
        } else false;
        if (!found) fail("--sizes={s}=...: no workload or case parameter of that name runs here", .{ns.name});
    }
    for (o.where.items) |wh| {
        const found = for (workloads.items) |w| {
            if (w.plan.cases.len > 0 and cases_mod.find(caseFrom(arena, w.name, w.plan.cases[0]).params, wh.param) != null) break true;
        } else false;
        if (!found) fail("--where={s}=...: no workload here has a case parameter of that name", .{wh.param});
    }
    for (workloads.items) |*w| if (w.plan.measure == .case or w.cases.len == 0) {
        w.sizes_fault = sizesFault(arena, w) catch fail("out of memory", .{});
    };
    if (o.list) listWorkloads(arena, workloads.items, skipped.items);

    var popts: profile_command.Options = .{ .unwind = o.unwind };
    popts.source_dirs = o.source_dirs;
    session = profile_command.openSession(arena, &popts);
    profile_command.calibrateCounters();
    armed = true;
    calibrateFloor(gpa);
    armed = false;

    const tty = native.isatty(1) != 0 and !agent.enabled;
    var out: Out = .{ .arena = arena };
    // Said first, so that nobody waits for an answer that cannot come. A suite
    // has the same words in its report.
    if (!suite_wire.active()) for (workloads.items) |*w| if (w.plan.max_growth != null and w.sizes_fault != null and !w.sizes_replaced) {
        writeFd(2, std.fmt.allocPrint(arena, "bench: {s}: {s}\n", .{ w.name, cannotBeChecked(arena, w) catch "max_growth cannot be checked" }) catch "");
    };
    if (!agent.enabled) {
        out.p("bench: {d} workload{s}, {s} build{s}\n", .{
            workloads.items.len,
            if (workloads.items.len == 1) "" else "s",
            if (session.instrumented) "instrumented (--fuzz)" else "plain",
            if (session.instrumented) ": NUMBERS ARE DISTORTED by coverage instrumentation and comparison tracing; rebuild without --fuzz to benchmark" else "",
        });
        for (skipped.items) |n| out.p("  {s}\n", .{n});
        writeFd(1, out.buf.items);
        out.buf.clearRetainingCapacity();
    }

    // Ctrl-C or a TERM ends the case that runs and skips the rest; the
    // report is still written for what was measured.
    if (native.windows) native.star_interrupt(&markInterrupted) else {
        var on_interrupt: std.c.Sigaction = .{ .handler = .{ .handler = &interrupt }, .mask = undefined, .flags = 0 };
        _ = std.c.sigemptyset(&on_interrupt.mask);
        _ = std.c.sigaction(.INT, &on_interrupt, null);
        _ = std.c.sigaction(.TERM, &on_interrupt, null);
    }
    armed = true;
    var raw = capture.RawStacks.init(gpa);
    const started = nowNs();
    for (workloads.items) |*w| {
        if (!tty) {
            // Agent mode keeps stdout for the report; a line per workload
            // on stderr shows the run is alive.
            var b: [512]u8 = undefined;
            writeFd(2, std.fmt.bufPrint(&b, "bench: measuring {s} ({d} case{s})\n", .{ w.name, w.cases.len, if (w.cases.len == 1) "" else "s" }) catch "");
        }
        measure(arena, gpa, &raw, w, &o, started, tty) catch fail("out of memory", .{});
        if (o.drift_sentinel) w.sentinel_drift = driftOf(arena, w.cases) catch fail("out of memory", .{});
    }
    armed = false;
    if (tty) writeFd(1, "\r\x1b[K");
    const total_ns = nowNs() - started;

    for (workloads.items) |*w| {
        const original_count = w.cases.len;
        settleCases(arena, gpa, w);
        if (suite_wire.active()) for (w.cases, 0..) |*c, i| {
            if (c.instances.len == 0) continue;
            emitSuiteCase(w, c, original_count + i) catch |err| fail("cannot record case: {s}", .{@errorName(err)});
        };
    }
    const table = model.Table.create(arena, session.instrumented) catch fail("out of memory", .{});
    for (workloads.items) |*w| {
        for (w.cases) |*c| {
            symbolize(arena, table, &raw, c) catch |err| fail("cannot symbolize: {s}", .{@errorName(err)});
        }
    }
    // Before the analysis, which names closures by their place in the source.
    bench_sources = table.sources(arena, o.source_dirs.items, session.executable) catch null;
    busy = busyWords(arena, workloads.items);
    analysis_table = table;
    for (workloads.items) |*w| analyse(arena, table, w) catch |err| fail("analysis failed: {s}", .{@errorName(err)});

    // Notes.
    var notes: std.ArrayList([]const u8) = .empty;
    notes.appendSlice(arena, table.notes.items) catch {};
    if (busy) |b| notes.append(arena, std.fmt.allocPrint(arena, "machine: {s}", .{b}) catch b) catch {};
    if (worstSentinelDrift(workloads.items)) |drift| if (@abs(drift) > 0.05) {
        notes.append(arena, std.fmt.allocPrint(arena, "machine: sentinel drift {s} between the first and the last round", .{fmtDriftPct(arena, drift)}) catch "") catch {};
    };
    for (skipped.items) |n| notes.append(arena, std.fmt.allocPrint(arena, "skipped: {s}", .{n}) catch n) catch {};
    const note = struct {
        fn add(list: *std.ArrayList([]const u8), a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
            list.append(a, std.fmt.allocPrint(a, fmt, args) catch return) catch return;
        }
    }.add;
    if (session.instrumented) {
        note(&notes, arena, "build: instrumented (--fuzz): every number here is distorted by sanitizer-coverage counters and comparison tracing (often several-fold); rebuild with roc build --debug (no --fuzz) to benchmark", .{});
    } else note(&notes, arena, "build: plain (no --fuzz): undistorted", .{});
    note(&notes, arena, "method: each case is measured in up to {d} rounds, each in a new process, and a round takes all cases in turn. A round has warm-up runs (at least 1, up to 10 ms or 200 runs), then timed runs; together the rounds make at least {d} runs and {d:.2} s, capped at {d:.2} s or {d} runs; every run is measured on its own, between the start of the Bench region and the hand-over of its result; setup is not measured", .{ max_rounds, o.min_runs, o.min_time_s, o.max_time_s, o.max_runs });
    if (counters.available and builtin.os.tag == .linux) {
        note(&notes, arena, "method: user-space instructions and cycles come from Linux perf events on the benchmark thread (read overhead {d} instructions / {d} cycles subtracted). Time comes from the monotonic clock", .{ counters.overhead.instructions, counters.overhead.cycles });
    } else if (counters.available) {
        note(&notes, arena, "method: instructions and cycles come from proc_pid_rusage (read overhead {d} instructions / {d} cycles subtracted); ns from the uptime clock ({d:.2} ns ticks)", .{ counters.overhead.instructions, counters.overhead.cycles, clock_tick_ns });
    } else note(&notes, arena, "method: time comes from the monotonic clock. Hardware counters are unavailable", .{});
    if (!counters.available) note(&notes, arena, "method: max_growth is judged on the CPU time of the measured thread: the median of the rounds' medians, with the difference between rounds as its error", .{});
    note(&notes, arena, "method: outliers are runs outside Tukey's fences (1.5 IQR beyond the quartiles); mad is the unscaled median absolute deviation", .{});
    if (o.cpu) note(&notes, arena, "cpu: sampled every {d} us, only inside the measured region, until {d} samples or {d:.2} s per case; stacks from {s}", .{ o.interval_us, o.cpu_samples, o.cpu_time_s, if (session.use_tables) "the executable's unwind tables" else "frame-pointer records" });
    if (o.allocs) note(&notes, arena, "allocations: profiles come from one run of each case", .{});
    if ((o.cpu or o.allocs) and !session.use_tables) note(&notes, arena, "stack walks can skip callers in code compiled without frame pointers", .{});
    note(&notes, arena, "growth: each cost is fitted as a fixed part plus a growing part c * g(n), weighted by each point's noise (the spread of its runs, or the sampling error of a share, plus {d:.0}%); the shape g is the simplest of 1, log n, n, n log n, n^2 and n^3 that fits about as well as the best c * n^k (within two standard errors), and a range of shapes is given when the sizes cannot tell them apart. exponent is the log-log slope over the measured sizes, fixed part included. A function's cost in a case is its inclusive share of CPU samples times the case's median {s}", .{ stats.noise_floor * 100, headlineName() });
    note(&notes, arena, "method: allocations and bytes count every request to the platform's allocator, which counts and tracks each one; that bookkeeping is part of the measured time and instructions", .{});
    if (!o.in_process) note(&notes, arena, "method: each round and each profile of a case runs in its own process, so a crash fails that case alone", .{});
    var failed: usize = 0;
    for (workloads.items) |w| for (w.cases) |c| {
        if (c.failed) |message| {
            failed += 1;
            note(&notes, arena, "{s}: {s} / {s}: {s}", .{ if (c.unfinished) "not judged" else "failed", w.name, c.label, message });
            continue;
        }
        if (o.allocs and c.profile_missing.len == 0 and c.instances.len == 0 and (c.alloc_profile_allocs != @as(u64, @intFromFloat(c.summary[3].median)))) note(&notes, arena, "allocations: {s} / {s}: the allocation pass saw {d} allocations, the timed runs a median of {d:.0}", .{ w.name, c.label, c.alloc_profile_allocs, c.summary[3].median });
        if (o.cpu and c.cpu_total >= min_shown_samples and c.cpu_total < 200) note(&notes, arena, "cpu: {s} / {s} has only {d} samples; its shares are rough", .{ w.name, c.label, c.cpu_total });
        if (o.cpu and c.cpu_incomplete > 0) note(&notes, arena, "cpu: {s} / {s}: {d} stack walks stopped short of the host boundary", .{ w.name, c.label, c.cpu_incomplete });
    };

    const most = if (suite_wire.active()) suite_wire.messageLimit() else std.math.maxInt(usize);
    const json = jsonWithin(arena, table, workloads.items, &o, notes.items, most) catch |err| fail("cannot build bench.json: {s}", .{@errorName(err)});
    if (suite_wire.active()) {
        suite_wire.emit(.run_measurement, .{
            .floor_insns = if (counters.available) floor.instructions else null,
            .floor_cycles = if (counters.available) floor.cycles else null,
            .floor_ns = floor.ns,
            .floor_insns_mad = if (counters.available) floor.instructions_mad else null,
            .floor_tolerance = if (counters.available) floorTolerance() else null,
            .instruction_jitter = if (counters.available) instructionJitter() else null,
            .large_blocks_enabled = true,
            .debug_info = table.debug_info,
        });
        suite_wire.emitRaw(.bench_report, json);
        for (workloads.items) |*w| {
            const reason = failureReason(arena, w) catch continue orelse continue;
            writeFd(2, std.fmt.allocPrint(arena, "{s}{s}\n", .{ verdicts.worker_mark, reason }) catch "");
        }
        table.deinit();
        const exit = exitCode(workloads.items, failed, &o);
        // Without this the exit status reads as a finding.
        if (exit == 1 and failures(workloads.items) == 0 and !grewTooFast(workloads.items, &o)) suite_wire.emit(.verdict, @as(u8, 1));
        std.c._exit(exit);
    }
    std.Io.Dir.createDirPath(.cwd(), io(), o.output) catch |err| fail("cannot create {s}: {s}", .{ o.output, @errorName(err) });
    const json_path = std.fs.path.join(arena, &.{ o.output, "bench.json" }) catch fail("out of memory", .{});
    const previous = loadPrevious(arena, o.output);
    quality.atomicWrite(arena, json_path, json) catch |err| fail("cannot write {s}: {s}", .{ json_path, @errorName(err) });
    const summary_path = std.fs.path.join(arena, &.{ o.output, summary_name }) catch fail("out of memory", .{});
    const keep: ?std.json.Value = if (std.mem.eql(u8, previous.source, summary_name)) previous.value else null;
    if (buildSummary(arena, workloads.items, keep)) |summary| {
        quality.atomicWrite(arena, summary_path, summary) catch |err| print("cannot write {s}: {s}\n", .{ summary_path, @errorName(err) });
    } else |err| print("cannot build {s}: {s}\n", .{ summary_path, @errorName(err) });
    const folded_dir = std.fs.path.join(arena, &.{ o.output, "folded" }) catch fail("out of memory", .{});
    std.Io.Dir.createDirPath(.cwd(), io(), folded_dir) catch |err| fail("cannot create {s}: {s}", .{ folded_dir, @errorName(err) });
    var folded_files: usize = 0;
    for (workloads.items) |w| for (w.cases) |c| {
        const base = std.fmt.allocPrint(arena, "{s}.{s}", .{ slug(arena, w.name), slug(arena, c.label) }) catch continue;
        const Spec = struct { name: []const u8, weights: []const [2]u64, on: bool };
        const specs = [_]Spec{ .{ .name = "cpu", .weights = c.cpu, .on = o.cpu }, .{ .name = "alloc_bytes", .weights = c.alloc_bytes, .on = o.allocs } };
        for (specs) |spec| if (spec.on) {
            const path = std.fmt.allocPrint(arena, "{s}/{s}.{s}.folded", .{ folded_dir, base, spec.name }) catch continue;
            writeFolded(arena, table, path, spec.weights) catch |err| print("cannot write {s}: {s}\n", .{ path, @errorName(err) });
            folded_files += 1;
        };
    };
    if (agent.enabled) {
        var flags: std.ArrayList([]const u8) = .empty;
        for (2..argc) |i| {
            const arg = std.mem.span(argv[i]);
            if (!std.mem.startsWith(u8, arg, "-") or std.mem.startsWith(u8, arg, "--target=") or std.mem.eql(u8, arg, "--serve") or std.mem.eql(u8, arg, "--no-open")) continue;
            flags.append(arena, arg) catch {};
        }
        printAgent(arena, table, workloads.items, &.{
            .super_linear = o.fail_on.super_linear,
            .exit_code = exitCode(workloads.items, failed, &o),
            .previous = previous,
            .executable = std.mem.span(argv[0]),
            .flags = flags.items,
            .json_path = json_path,
            .folded_dir = folded_dir,
            .notes = notes.items,
            .total_ns = total_ns,
        });
        table.deinit();
        std.c._exit(exitCode(workloads.items, failed, &o));
    }
    for (workloads.items) |*w| printWorkload(&out, table, w);
    if (busy) |b| out.p("\nWARNING: {s}\n", .{b});
    if (worstSentinelDrift(workloads.items)) |drift| if (@abs(drift) > 0.05) {
        out.p("\nWARNING: sentinel drift {s} (machine speed changed during the run)\n", .{fmtDriftPct(out.arena, drift)});
    };
    out.p("\nmeasured in {d:.1} s; wrote {s}, {d} folded stack files in {s}", .{ @as(f64, @floatFromInt(total_ns)) / 1e9, json_path, folded_files, folded_dir });
    out.p("\n", .{});
    const broken = failures(workloads.items);
    if (broken > 0) out.p("{d} case{s} FAILED and left out of the growth fits; see the FAILED rows above\n", .{ broken, if (broken == 1) "" else "s" });
    if (failed > broken) out.p("{d} case{s} NOT JUDGED and left out of the growth fits; see the NOT JUDGED rows above\n", .{ failed - broken, if (failed - broken == 1) "" else "s" });
    for (workloads.items) |*w| if (w.ceiling.over) out.p("{s}: OVER its max_growth {s}: {s} grow {s} against {s}{s}\n", .{ w.name, w.plan.max_growth.?.words(arena), judgedName(), growPhrase(arena, w.ceiling.growth.?, null) catch "?", w.ceiling.axis, if (o.fail_on.max_growth) "; exit 1" else "" });
    const limits = limitWords(arena, workloads.items);
    if (limits.len > 0) out.p("{s}\n", .{limits});
    for (workloads.items) |*w| if (w.ceiling.never) out.p("\n{s}: {s}\n{s}{s}\n", .{ w.name, w.ceiling.note, benchmark_fault, if (o.fail_on.max_growth) "; exit 1" else "" });
    if (o.fail_on.super_linear) out.p("{s}", .{superLinearLines(arena, workloads.items)});
    writeFd(1, out.buf.items);
    table.deinit();
    if (o.serve) serveReport(arena, argc, argv, workloads.items, json, &o);
    std.c._exit(exitCode(workloads.items, failed, &o));
}

/// Whether a workload has a limit and declares no case to check it on. That is
/// reported as every limit that can never be checked, and not only left out.
fn limitWithoutCases(kind: Kind, plan: Plan, o: *const Options) bool {
    return kind == .workload and plan.max_growth != null and plan.cases.len == 0 and !o.replacesSizes();
}

/// What failed in one workload, as a sentence.
fn failureReason(arena: std.mem.Allocator, w: *const Workload) !?[]const u8 {
    for (w.cases) |c| if (c.failed) |why| if (!c.unfinished) return try reasons_of.benchCase(arena, c.label, why);
    if (!w.ceiling.over) {
        for (w.cases) |c| if (c.failed) |why| return try reasons_of.benchCase(arena, c.label, why);
        return if (w.ceiling.never) w.ceiling.note else null;
    }
    return try reasons_of.growth(arena, headlineName(), try shapeWords(arena, w.ceiling.growth.?), w.ceiling.axis, w.plan.max_growth.?.words(arena));
}

/// `--serve`: hand this run's report to the report server, with what it
/// needs to run a workload again the same way.
fn serveReport(arena: std.mem.Allocator, argc: usize, argv: [*][*:0]u8, workloads: []const Workload, json: []const u8, o: *const Options) noreturn {
    var flags: std.ArrayList([]const u8) = .empty;
    const own = [_][]const u8{ "--serve", "--no-open", "--agent", "--port=", "--output=", "--target=", "--sizes=", "--max-size=", "--scale=" };
    for (2..argc) |i| {
        const arg = std.mem.span(argv[i]);
        if (!std.mem.startsWith(u8, arg, "-")) continue;
        const skip = for (own) |prefix| {
            if (std.mem.eql(u8, arg, prefix) or (prefix[prefix.len - 1] == '=' and std.mem.startsWith(u8, arg, prefix))) break true;
        } else false;
        if (!skip) flags.append(arena, arg) catch {};
    }
    var list: std.ArrayList(bench_serve.Workload) = .empty;
    for (workloads) |w| {
        var sizes: std.ArrayList(u64) = .empty;
        for (w.cases) |c| if (c.size) |n| sizes.append(arena, n) catch {};
        list.append(arena, .{ .name = w.name, .sized = w.kind == .workload, .sizes = sizes.items }) catch {};
    }
    bench_serve.run(.{
        .executable = session.executable,
        .target = std.fs.path.basename(session.executable),
        .instrumented = session.instrumented,
        .json = json,
        .output = o.output,
        .workloads = list.items,
        .flags = flags.items,
        .port = o.port,
        .open_browser = o.open_browser,
    });
}

const print = profile_command.print;

test "worstSentinelDrift selects largest magnitude drift across multiple workloads" {
    const empty_workloads: []const Workload = &.{};
    try std.testing.expectEqual(@as(?f64, null), worstSentinelDrift(empty_workloads));

    const multi = [_]Workload{
        .{ .index = 0, .name = "w0", .kind = .workload, .cases = &.{}, .sentinel_drift = 0.01 },
        .{ .index = 1, .name = "w1", .kind = .workload, .cases = &.{}, .sentinel_drift = -0.14 },
        .{ .index = 2, .name = "w2", .kind = .workload, .cases = &.{}, .sentinel_drift = 0.08 },
    };
    try std.testing.expectEqual(@as(?f64, -0.14), worstSentinelDrift(&multi));
}

test "formatAgent promotes failed cases, shows sentinel_drift across workloads, and omits --fuzz from rebuild" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var sess: profile_command.Session = undefined;
    sess.instrumented = true;
    sess.executable = "./bench-fuzz";
    sess.source_dirs = &.{};
    const prev_session = session;
    session = &sess;
    defer session = prev_session;

    var src_map: model.SourceMap = .empty;
    try src_map.put(arena, "App", .{ .path = "App.roc", .text = "app [target] { pf: \"...\" }\n" });
    const prev_sources = bench_sources;
    bench_sources = &src_map;
    defer bench_sources = prev_sources;

    const prev_busy = busy;
    busy = null;
    defer busy = prev_busy;

    const table = try model.Table.create(arena, true);
    defer table.deinit();

    var cases0 = [_]Case{
        .{ .label = "size 10", .group = "size 10", .size = 10, .bytes = &.{}, .runs = 10 },
        .{ .label = "size 100", .group = "size 100", .size = 100, .bytes = &.{}, .runs = 0, .failed = "[roc crashed] out of memory" },
    };
    var cases1 = [_]Case{
        .{ .label = "scenario", .group = "scenario", .size = null, .bytes = &.{}, .runs = 5 },
    };

    const f_site = Site{ .name = "work", .module = "App", .line = 12, .bytes = 512, .count = 10 };
    const blamed_fn = [_]Blamed{.{
        .row = .{
            .frame = 0,
            .name = "work",
            .module = "App",
            .kind = .roc,
            .decl_line = 12,
            .per_case = &.{},
            .share_largest = 0.85,
            .fit = null,
        },
        .part = 0.85,
        .line = 12,
        .path = &.{},
    }};
    var w0_ranked: std.ArrayList(Finding) = .empty;
    try w0_ranked.append(arena, .{
        .text = "waste",
        .severity = .info,
        .score = 3.0,
        .metric = "",
        .growth = null,
        .profile = .alloc_bytes,
        .blame = &.{},
        .sites = &.{f_site},
    });
    try w0_ranked.append(arena, .{
        .text = "hotspots",
        .severity = .info,
        .score = 2.0,
        .metric = "",
        .growth = null,
        .profile = .cpu,
        .blame = &blamed_fn,
    });
    try w0_ranked.append(arena, .{
        .text = "alloc_hotspots",
        .severity = .info,
        .score = 1.0,
        .metric = "",
        .growth = null,
        .profile = .alloc_bytes,
        .blame = &blamed_fn,
    });
    const workloads = [_]Workload{
        .{ .index = 0, .name = "w0", .kind = .workload, .cases = &cases0, .ranked = w0_ranked, .largest = 0, .sentinel_drift = 0.02 },
        .{ .index = 1, .name = "w1", .kind = .scenario, .cases = &cases1, .sentinel_drift = 0.12 },
        // A limit without a case still has its part of the report.
        .{ .index = 2, .name = "w2", .kind = .workload, .cases = &.{} },
    };

    const doc = formatAgent(arena, table, &workloads, &.{
        .executable = "./bench-fuzz",
        .flags = &.{},
        .json_path = "bench.json",
        .folded_dir = "folded",
        .notes = &.{},
        .total_ns = 1_500_000_000,
        .exit_code = 1,
    });
    const out = doc.buf.items;

    try std.testing.expect(std.mem.indexOf(u8, out, "verdict: FAIL (exit 1): 1 case failed (first: w0 / n=100: [roc crashed] out of memory)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "WARNING: sentinel drift +12.0%") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "### 1. w0 / n=100: FAILED") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "- evidence: [roc crashed] out of memory") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "### 2. w0: waste") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "### 3. w0: where the time goes") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "### 4. w0: where the time goes") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "the same functions as finding 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "sentinel drift: +12.0% (machine speed drifted over the run)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "roc build --debug App.roc --output=./bench-fuzz-next") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "roc build --fuzz") == null);

    var console_out: Out = .{ .arena = arena };
    printWorkload(&console_out, table, &workloads[1]);
    try std.testing.expect(std.mem.indexOf(u8, console_out.buf.items, "sentinel drift: +12.0%") != null);

    const o: Options = .{};
    const json = try buildJson(arena, table, &workloads, &o, &.{});
    try std.testing.expect(std.mem.indexOf(u8, json, "\"sentinel_drift\":0.12") != null);
}

test "one crashed instance fails its case, the run and the recorded reason" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cases: [6]Case = undefined;
    for (&cases, 0..) |*c, i| {
        const size: u64 = if (i < 3) 1000 else 2000;
        c.* = .{ .label = if (i < 3) "small" else "large", .group = if (i < 3) "size 1000" else "size 2000", .size = size, .seed = i % 3 + 1, .bytes = &.{}, .runs = 5 };
        c.summary[0] = .{ .median = 100, .n = 5 };
        try c.cpu_raw.put(arena, 7, 3);
    }
    cases[4].failed = "in run: [roc crashed] seed two always crashes";
    var w: Workload = .{ .index = 0, .name = "w", .kind = .workload, .cases = &cases, .ceiling = .{ .judged = true } };
    settleCases(arena, arena, &w);
    try std.testing.expectEqual(2, w.cases.len);
    try std.testing.expect(w.cases[0].failed == null and w.cases[0].runs == 15 and w.cases[0].cpu_raw.count() == 1);
    const c = &w.cases[1];
    try std.testing.expectEqualStrings("1 of 3 instances failed: seed 2: in run: [roc crashed] seed two always crashes", c.failed orelse return error.CrashReadAsPass);
    try std.testing.expectEqualStrings("run", failedStage(c).?);
    // The other seeds' figures stay, but no profile is drawn from them.
    try std.testing.expectEqual(10, c.runs);
    try std.testing.expectEqual(100, c.summary[0].median);
    try std.testing.expectEqual(0, c.cpu_raw.count());
    try std.testing.expectEqualStrings("Case `size 2000` failed: 1 of 3 instances failed: seed 2: in run: [roc crashed] seed two always crashes", (try failureReason(arena, &w)).?);
}

test "a case that ran out of time is not judged, and one that crashed has failed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cases: [2]Case = undefined;
    for (&cases, 0..) |*c, i| c.* = .{ .label = "size", .group = "size", .size = 9, .seed = i + 1, .bytes = &.{}, .runs = 5 };
    try addRound(arena, &cases[0], &.{ .label = "", .size = 9, .bytes = &.{}, .failed = "timed out after 5 s (--timeout)", .unfinished = true }, 0);
    var w: Workload = .{ .index = 0, .name = "w", .kind = .workload, .cases = &cases };
    var one = aggregate(arena, arena, &cases);
    w.cases = (&one)[0..1];
    try std.testing.expectEqual(0, failures(&.{w}));
    try std.testing.expectEqualStrings("NOT JUDGED", failedWord(&one));
    try std.testing.expect(std.mem.indexOf(u8, (try failureReason(arena, &w)).?, "failed") == null);
    // A process that is killed has not failed either, and one that crashed has.
    const killed: exit_cause.Status = if (native.windows) .{ .exit = 1 } else .{ .signal = @backingInt(std.c.SIG.KILL) };
    settleEnd(arena, &cases[1], killed, "measuring\n", "killed");
    try std.testing.expect(cases[1].unfinished);
    try std.testing.expectEqualStrings("stopped from outside: measuring (killed)", cases[1].failed.?);
    // Roc's own count over the limit is the case's failure; memory that only
    // the process shows is not.
    var held: Case = cases[1];
    settleProcessLimit(arena, &held, "");
    try std.testing.expect(held.unfinished);
    settleProcessLimit(arena, &held, memory_limit.mark ++ "Roc held 9 bytes at once\n (in run)");
    try std.testing.expect(!held.unfinished and std.mem.indexOf(u8, held.failed.?, "in run: " ++ memory_limit.mark ++ "Roc held 9 bytes") != null);
    settleEnd(arena, &cases[1], .{ .exit = 1 }, "[roc crashed] no\n (in run)", "exit code 1");
    try std.testing.expect(!cases[1].unfinished);
    one = aggregate(arena, arena, &cases);
    try std.testing.expectEqual(1, failures(&.{w}));
    try std.testing.expectEqualStrings("FAILED", failedWord(&one));
}

test "bench --agent claims a change only between comparable builds, and never of time" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sess: profile_command.Session = undefined;
    sess.instrumented = false;
    const prev_session = session;
    session = &sess;
    defer session = prev_session;

    var cases = [_]Case{.{ .label = "size 100", .group = "size 100", .size = 100, .bytes = &.{}, .runs = 1000 }};
    cases[0].summary[0] = .{ .median = 2_350_000, .mad = 100, .n = 1000 };
    cases[0].summary[3] = .{ .median = 400, .mad = 0, .n = 1000 };
    cases[0].summary[4] = .{ .median = 8000, .mad = 0, .n = 1000 };
    const workloads = [_]Workload{.{ .index = 0, .name = "w", .kind = .workload, .cases = &cases }};
    const earlier = try buildSummary(arena, &workloads, null);

    // The same program, launched again on a slower minute, with one real
    // change: twice the allocations.
    cases[0].summary[0].median = 1_000_000;
    cases[0].summary[3].median = 800;
    const compare = struct {
        fn f(a: std.mem.Allocator, now: []const Workload, text: []const u8) ![]const u8 {
            var doc = agent.Doc.init(a);
            printChanges(&doc, a, now, try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}), summary_name);
            return doc.buf.items;
        }
    }.f;
    const same = try compare(arena, &workloads, earlier);
    try std.testing.expect(std.mem.indexOf(u8, same, "2.35 ms ±0% -> 1.00 ms ±0% (not judged)") != null);
    try std.testing.expect(std.mem.indexOf(u8, same, "2.35x") == null);
    try std.testing.expect(std.mem.indexOf(u8, same, "(2.00x more)") != null);
    try std.testing.expect(std.mem.indexOf(u8, same, "(within noise)") != null);

    const replaced = struct {
        fn f(a: std.mem.Allocator, text: []const u8, from: []const u8, to: []const u8) ![]const u8 {
            try std.testing.expect(std.mem.indexOf(u8, text, from) != null);
            return std.mem.replaceOwned(u8, a, text, from, to);
        }
    }.f;
    for ([_][3][]const u8{
        .{ "\"build\":{\"instrumented\":false", "\"build\":{\"instrumented\":true", "was instrumented" },
        .{ "\"system\":\"", "\"system\":\"other-", "was on other-" },
        .{ measurement_version, "another/0", "another version of roc-star" },
        .{ "\"build\":", "\"unknown\":", "did not record how it was built" },
    }) |case| {
        const text = try compare(arena, &workloads, try replaced(arena, earlier, case[0], case[1]));
        try std.testing.expect(std.mem.indexOf(u8, text, "w: not compared: ") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, case[2]) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "2.00x") == null);
    }
}

test "the error of a time is what its rounds differ by" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cases: [3]Case = undefined;
    for (&cases, [_][4]f64{ .{ 100, 110, 90, 100 }, .{ 200, 200, 200, 200 }, .{ 400, 0, 0, 0 } }) |*c, medians| {
        c.* = .{ .label = "", .size = 1, .bytes = &.{} };
        for (medians, 0..) |median, round| {
            if (median == 0) continue;
            // The runs of a round agree within a thousandth, which says
            // nothing of the next round.
            var one: Case = .{ .label = "", .size = 1, .bytes = &.{}, .runs = 3 };
            const ns: u64 = @intFromFloat(median * 1000);
            one.cpu_values = try arena.dupe(u64, &.{ ns - 100, ns, ns + 100 });
            for (&one.values) |*vs| vs.* = one.cpu_values;
            try addRound(arena, c, &one, round);
        }
    }
    try settleTimes(arena, &cases);
    try std.testing.expectEqual(100_000, cases[0].cpu_ns);
    try std.testing.expectEqual(12, cases[0].runs);
    try std.testing.expectEqual(12, cases[0].summary[0].n);
    // 8% between rounds, over two for four of them.
    try std.testing.expectApproxEqAbs(0.051, cases[0].cpu_error, 0.002);
    // Rounds that happen to agree, and a case of one round, take the sweep's.
    try std.testing.expectApproxEqAbs(0.036, cases[1].cpu_error, 0.002);
    try std.testing.expectApproxEqAbs(2 * cases[1].cpu_error, cases[2].cpu_error, 0.0001);
    try std.testing.expect(caseNoise(&cases[1], 0) >= cases[1].cpu_error);
}

test "a limit reached while recording stacks does not fail the case" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c: Case = .{ .label = "size 9", .size = 9, .bytes = &.{}, .runs = 10 };
    try addProfile(arena, &c, &.{ .label = "", .size = 9, .bytes = &.{}, .failed = "timed out after 300 s (--timeout)", .limited = true }, .allocs);
    try std.testing.expectEqual(null, c.failed);
    try std.testing.expectEqualStrings("the allocation profile is missing: roc-star's own recording of the stacks timed out after 300 s (--timeout)", c.profile_missing);
    try addProfile(arena, &c, &.{ .label = "", .size = 9, .bytes = &.{}, .failed = "in run: [roc crashed] late" }, .cpu);
    try std.testing.expectEqualStrings("in run: [roc crashed] late", c.failed.?);
}

test "the largest profiles are left out of a report that is too long" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var table: model.Table = .{ .builder = .{ .arena = arena, .symbolizer = null, .instrumented = false } };
    // "10," is 3 bytes: the stacks take 30, 60, 3 and 9.
    for ([_]usize{ 10, 20, 1, 3 }) |depth| {
        const stack = try arena.alloc(u32, depth);
        @memset(stack, 10);
        try table.builder.stacks.append(arena, stack);
    }
    const blank: Case = .{ .label = "size 9", .size = 9, .bytes = &.{}, .runs = 10 };
    var cases = [_]Case{ blank, blank };
    cases[0].cpu = &.{ .{ 2, 5 }, .{ 3, 1 } };
    cases[0].allocs = &.{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 } };
    cases[0].alloc_bytes = cases[0].allocs;
    cases[1].allocs = &.{.{ 0, 1 }};
    cases[1].alloc_bytes = cases[1].allocs;
    const workloads = [_]Workload{.{ .index = 0, .name = "w", .kind = .workload, .cases = &cases }};

    try std.testing.expect(try leaveOutProfiles(arena, &table, &workloads, 200, 150));
    try std.testing.expectEqualStrings("the allocation profile is missing: roc-star's own recording of the stacks takes 93 B of a report of 200 B, which may hold 150 B", cases[0].profile_missing);
    try std.testing.expectEqual(0, cases[0].allocs.len + cases[0].alloc_bytes.len);
    // A stack that a kept profile uses stays, and so do the profiles that fit.
    for ([_]usize{ 10, 0, 1, 3 }, table.stacks()) |depth, stack| try std.testing.expectEqual(depth, stack.len);
    try std.testing.expectEqual(2, cases[0].cpu.len);
    try std.testing.expectEqual(1, cases[1].allocs.len);
    try std.testing.expectEqualStrings("", cases[1].profile_missing);
    try std.testing.expectEqual(10, cases[0].runs);

    // With no profile left the report is as short as it can be.
    try std.testing.expect(try leaveOutProfiles(arena, &table, &workloads, 200, 1));
    try std.testing.expect(!try leaveOutProfiles(arena, &table, &workloads, 200, 1));
}

test "--fail-on=super-linear fails a time only by the rule of a declared limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const previous_session = session;
    const available = counters.available;
    defer {
        session = previous_session;
        counters.available = available;
    }
    var sess: profile_command.Session = undefined;
    sess.instrumented = false;
    session = &sess;
    const sizes = [_]f64{ 256, 512, 1024, 2048, 4096, 8192 };
    const noise: [sizes.len]f64 = @splat(0.02);
    const o: Options = .{ .fail_on = .{ .super_linear = true } };
    for ([_]struct { counted: bool, power: f64, limit: ?Shape = null, exit: u8, severity: Severity }{
        // n log n, or linear code that outgrew a cache.
        .{ .counted = false, .power = 1.2, .exit = 0, .severity = .info },
        .{ .counted = false, .power = 2, .exit = 1, .severity = .major },
        .{ .counted = true, .power = 1.2, .exit = 1, .severity = .minor },
        .{ .counted = true, .power = 1, .exit = 0, .severity = .info },
        // The author expects it.
        .{ .counted = true, .power = 2, .limit = .quadratic, .exit = 0, .severity = .major },
    }) |case| {
        counters.available = case.counted;
        var costs: [sizes.len]f64 = undefined;
        for (&costs, sizes) |*cost, n| cost.* = 100 * std.math.pow(f64, n, case.power);
        const fit = stats.fitWithNoise(&sizes, &costs, &noise).?;
        const limit: ?Ceiling = if (case.limit) |shape| .{ .shape = shape } else null;
        var w: Workload = .{ .index = 0, .name = "w", .kind = .workload, .cases = &.{}, .plan = .{ .cases = &.{}, .max_growth = limit, .measure = .case } };
        try w.axes.append(arena, .{ .name = "size", .source = "case", .fit = fit, .times = if (case.counted) null else .{ .sizes = &sizes, .costs = &costs } });
        try judgeCeiling(arena, &w);
        try judgeSuperLinear(arena, &w);
        const workloads = [_]Workload{w};
        try std.testing.expectEqual(case.exit, exitCode(&workloads, 0, &o));
        try std.testing.expectEqual(case.severity, try headlineSeverity(arena, &w, fit));
        // Silence is not an answer about a workload that was not judged.
        const said = superLinearLines(arena, &workloads);
        if (!case.counted) try std.testing.expect(std.mem.indexOf(u8, said, if (case.exit == 0) "NOT JUDGED, and does not fail" else "exit 1") != null);
    }
}

test "a limit that is not judged says what is ruled out, and is not kept" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const previous_session = session;
    const available = counters.available;
    defer {
        session = previous_session;
        counters.available = available;
    }
    counters.available = false;
    var sess: profile_command.Session = undefined;
    sess.instrumented = false;
    session = &sess;
    const sizes = [_]f64{ 256, 512, 1024, 2048, 4096, 8192 };
    const noise: [sizes.len]f64 = @splat(0.04);
    var costs: [sizes.len]f64 = undefined;
    for (&costs, sizes) |*cost, n| cost.* = 100 * std.math.pow(f64, n, 1.05);
    const near: AxisGrowth = .{ .name = "size", .source = "case", .fit = stats.fitWithNoise(&sizes, &costs, &noise).?, .times = .{ .sizes = &sizes, .costs = &costs } };
    var w: Workload = .{ .index = 0, .name = "w", .kind = .workload, .cases = &.{}, .plan = .{ .cases = &.{}, .max_growth = .{ .shape = .linear }, .measure = .case } };
    try w.axes.append(arena, near);
    try judgeCeiling(arena, &w);
    try std.testing.expect(!w.ceiling.judged and !w.ceiling.over);
    try std.testing.expectApproxEqAbs(1.3, w.ceiling.ruled_out.?, 1e-9);
    try std.testing.expect(std.mem.startsWith(u8, w.ceiling.note, "max_growth Linear is not judged: size: between linear and n log n, and growth of n^1.3 or more is ruled out at these sizes, so"));
    try std.testing.expectEqualStrings("max_growth: of 1 declared limit, 0 kept, 0 exceeded, 1 NOT JUDGED, of which 1 with growth of n^1.3 or more ruled out", limitWords(arena, &.{w}));

    // Nothing is ruled out for the workload when one of its axes is open.
    var two: Workload = .{ .index = 0, .name = "w", .kind = .workload, .cases = &.{}, .plan = w.plan };
    try two.axes.append(arena, near);
    try two.axes.append(arena, .{ .name = "width", .source = "case", .reason = "too few cases along it" });
    try judgeCeiling(arena, &two);
    try std.testing.expectEqual(null, two.ceiling.ruled_out);
    try std.testing.expect(two.axes.items[0].ruled_out != null);
    try std.testing.expect(std.mem.endsWith(u8, two.ceiling.note, "; width: too few cases along it; these measurements cannot rule out any growth rate"));
}

test "a time is not judged on a --fuzz build" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const previous_session = session;
    const available = counters.available;
    defer {
        session = previous_session;
        counters.available = available;
    }
    counters.available = false;
    var sess: profile_command.Session = undefined;
    session = &sess;
    const sizes = [_]f64{ 1000, 2000, 4000, 8000, 16000 };
    var costs: [sizes.len]f64 = undefined;
    for (&costs, sizes) |*cost, n| cost.* = n * n;
    const noise: [sizes.len]f64 = @splat(0.03);
    const fit = stats.fitWithNoise(&sizes, &costs, &noise).?;
    for ([_]struct { fuzz: bool, over: bool, says: []const u8 }{
        .{ .fuzz = false, .over = true, .says = "over max_growth Linear: ns of CPU time grow as quadratic against size" },
        .{ .fuzz = true, .over = false, .says = "a --fuzz build distorts time" },
    }) |case| {
        sess.instrumented = case.fuzz;
        var w: Workload = .{ .index = 0, .name = "w", .kind = .workload, .cases = &.{}, .plan = .{ .cases = &.{}, .max_growth = .{ .shape = .linear }, .measure = .case } };
        try w.axes.append(arena, .{ .name = "size", .source = "case", .fit = fit, .times = .{ .sizes = &sizes, .costs = &costs } });
        try judgeCeiling(arena, &w);
        try std.testing.expectEqual(case.over, w.ceiling.over);
        try std.testing.expectEqual(case.over, w.ceiling.judged);
        try std.testing.expect(std.mem.indexOf(u8, w.ceiling.note, case.says) != null);
    }
}

test "the verdict on a growth limit is in words in every state" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const available = counters.available;
    defer counters.available = available;
    counters.available = true;
    const sizes = [_]f64{ 1000, 2000, 4000, 8000 };
    const noise: [sizes.len]f64 = @splat(0.001);
    for ([_]struct { f64, Shape, []const u8 }{
        .{ 1, .linear, "within max_growth Linear: instructions grow as linear against size" },
        .{ 1, .quadratic, "within max_growth Quadratic, and it grows no faster than Linear: max_growth could be Linear" },
        .{ 2, .linear, "over max_growth Linear: instructions grow as quadratic against size" },
    }) |case| {
        const power, const shape, const expected = case;
        var costs: [sizes.len]f64 = undefined;
        for (&costs, sizes) |*cost, n| cost.* = 100 * std.math.pow(f64, n, power);
        var w: Workload = .{ .index = 0, .name = "w", .kind = .workload, .cases = &.{}, .plan = .{ .cases = &.{}, .max_growth = .{ .shape = shape }, .measure = .case } };
        try w.axes.append(arena, .{ .name = "size", .source = "case", .fit = stats.fitWithNoise(&sizes, &costs, &noise).? });
        try judgeCeiling(arena, &w);
        try std.testing.expectEqualStrings(expected, w.ceiling.note);
    }
    for ([_]@FieldType(Plan, "measure"){ .case, .input }) |measured| {
        var none: Workload = .{ .index = 0, .name = "w", .kind = .workload, .cases = &.{}, .plan = .{ .cases = &.{}, .max_growth = .{ .shape = .linear }, .measure = measured } };
        none.sizes_fault = try sizesFault(arena, &none);
        try judgeCeiling(arena, &none);
        try std.testing.expectEqualStrings("max_growth Linear cannot be checked. It has no cases.", none.ceiling.note);
        try std.testing.expectEqual(1, exitCode(&.{none}, 0, &.{}));
    }
}

test "a limit without a declared case is at fault, unless the command line chose the cases" {
    const limited: Plan = .{ .cases = &.{}, .max_growth = .{ .shape = .linear }, .measure = .case };
    const free: Plan = .{ .cases = &.{}, .max_growth = null, .measure = .case };
    const declared: Plan = .{ .cases = &.{""}, .max_growth = .{ .shape = .linear }, .measure = .case };
    try std.testing.expect(limitWithoutCases(.workload, limited, &.{}));
    try std.testing.expect(!limitWithoutCases(.workload, free, &.{}));
    try std.testing.expect(!limitWithoutCases(.workload, declared, &.{}));
    try std.testing.expect(!limitWithoutCases(.scenario, limited, &.{}));
    try std.testing.expect(!limitWithoutCases(.workload, limited, &.{ .max_size = 10 }));
    try std.testing.expect(!limitWithoutCases(.workload, limited, &.{ .scale = 2 }));
}

test "a limit that cannot be judged says which of the reasons it is" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const available = counters.available;
    const tick = clock_tick_ns;
    defer {
        counters.available = available;
        clock_tick_ns = tick;
    }
    counters.available = false;
    clock_tick_ns = 100;
    const dec = struct {
        fn of(a: std.mem.Allocator, tenths: i128) ![]u8 {
            var b: [16]u8 = undefined;
            std.mem.writeInt(i128, &b, tenths * 100_000_000_000_000_000, .little);
            return std.mem.concat(a, u8, &.{ &cases_mod.prefix, &.{14}, &b });
        }
    }.of;
    const short = ": give it larger sizes, or have `run` do the work many times";
    for ([_]struct { [5]i128, [5]f64, []const u8 }{
        // Declared in no order; text would put 16384 before 4096.
        .{ .{ 163840, 10240, 40960, 2560, 655360 }, @splat(0), "max_growth Constant is not judged: size: each run is shorter than one tick of the 100 ns clock" ++ short },
        .{ .{ 163840, 10240, 40960, 2560, 655360 }, .{ 0, 0, 0, 0, 2000 }, "max_growth Constant is not judged: size: a run is shorter than one tick of the 100 ns clock at 4 of its sizes, and too few sizes are left" ++ short },
        .{ .{ 163840, 10240, 40960, 2560, 655360 }, .{ 100, 100, 200, 200, 300 }, "max_growth Constant is not judged: size: the longest case takes 300 ns, a few ticks of the 100.0 ns clock" ++ short },
        .{ .{ 20, 30, 20, 30, 20 }, @splat(5000), "max_growth Constant cannot be checked. It has 2 sizes (2, 3), and measuring how a cost grows takes at least 4, the largest at least 4 times the smallest. Try [2, 3, 5, 6, 8]." },
        .{ .{ 5, 10, 15, 95, 105 }, @splat(5000), "max_growth Constant cannot be checked. Sizes must be whole numbers, and size is 0.5 in one case." },
        .{ @splat(640), @splat(5000), "max_growth Constant cannot be checked. It has 1 size (64), and measuring how a cost grows takes at least 4, the largest at least 4 times the smallest. Try [4, 8, 16, 32, 64]." },
    }) |case| {
        const tenths, const times, const expected = case;
        var cases: [5]Case = undefined;
        for (&cases, tenths) |*c, n| c.* = caseFrom(arena, "w", try dec(arena, n));
        var ignored: std.ArrayList([]const u8) = .empty;
        const sweep = sweepOf(arena, &cases);
        const ordered = arrange(arena, &cases, sweep, &ignored);
        for (ordered, times[0..ordered.len], 0..) |*c, ns, i| {
            c.summary[0].median = ns;
            c.cpu_ns = ns;
            if (i > 0) try std.testing.expect(ordered[i - 1].params[0].value.number().? < c.params[0].value.number().?);
        }
        var w: Workload = .{ .index = 0, .name = "w", .kind = .workload, .cases = ordered, .plan = .{ .cases = &.{}, .max_growth = .{ .shape = .constant }, .measure = .case }, .axis = sweep orelse "size" };
        w.sizes_fault = try sizesFault(arena, &w);
        try axisGrowths(arena, &w);
        try judgeCeiling(arena, &w);
        try std.testing.expect(!w.ceiling.judged);
        try std.testing.expectEqualStrings(if (w.ceiling.never) expected else try std.mem.concat(arena, u8, &.{ expected, "; these measurements cannot rule out any growth rate" }), w.ceiling.note);
        try std.testing.expectEqual(null, w.ceiling.ruled_out);
        try std.testing.expectEqual(std.mem.indexOf(u8, expected, "cannot") != null, w.ceiling.never);
    }
}

test "the times of a case decide whether it met its deadline, not when it was looked at" {
    const ms = std.time.ns_per_ms;
    const d: Deadline = .{ .started_ns = 5000 * ms, .limit_ns = 10 * ms };
    const State = @TypeOf(d.state(0, null));
    for ([_]struct { now: u64, done: ?u64, state: State }{
        .{ .now = 5009, .done = null, .state = .open },
        // Done in time, and the word of it can still be on its way.
        .{ .now = 5060, .done = null, .state = .open },
        .{ .now = 5111, .done = null, .state = .late },
        .{ .now = 5009, .done = 5008, .state = .met },
        .{ .now = 5090, .done = 5010, .state = .met },
        .{ .now = 9000, .done = 5010, .state = .met },
        // Over before anybody looked, and late all the same.
        .{ .now = 5012, .done = 5011, .state = .late },
        .{ .now = 9000, .done = 5011, .state = .late },
    }) |case| try std.testing.expectEqual(case.state, d.state(case.now * ms, if (case.done) |at| at * ms else null));

    // A wait ends when the time does, and is never empty.
    for ([_][2]u64{ .{ 5000, 10 }, .{ 5008, 2 }, .{ 5010, 100 }, .{ 5095, 15 }, .{ 6000, 1 } }) |case|
        try std.testing.expectEqual(case[1], d.waitMs(case[0] * ms));
    const long: Deadline = .{ .started_ns = 0, .limit_ns = std.math.maxInt(u64) };
    try std.testing.expectEqual(100, long.waitMs(5));
    try std.testing.expectEqual(State.open, long.state(5, null));
}

fn testParam(name: []const u8, value: u64) cases_mod.Param {
    return .{ .name = name, .value = .{ .int = .{ .value = value, .offset = 0, .width = 8, .signed = false } } };
}

/// A workload of the cases that `sizes` names, each measured at `cost` times
/// its size.
fn testSweep(arena: std.mem.Allocator, sizes: []const u64, cost: f64) !Workload {
    const cases = try arena.alloc(Case, sizes.len);
    for (cases, sizes) |*c, n| {
        const params = try arena.dupe(cases_mod.Param, &.{testParam("size", n)});
        c.* = .{ .label = try std.fmt.allocPrint(arena, "size {d}", .{n}), .group = "", .size = n, .params = params, .bytes = &.{} };
        c.cpu_ns = cost * @as(f64, @floatFromInt(n));
        c.summary[0].median = c.cpu_ns;
        c.summary[1].median = c.cpu_ns;
    }
    return .{ .index = 0, .name = "tidy", .kind = .workload, .cases = cases, .plan = .{ .cases = &.{}, .max_growth = .{ .shape = .linear }, .measure = .case } };
}

test "a limit that the declared sizes can never check fails the bench, and nothing else that is open does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const available = counters.available;
    const previous_session = session;
    defer {
        counters.available = available;
        session = previous_session;
    }
    var sess: profile_command.Session = undefined;
    sess.instrumented = false;
    session = &sess;
    const needs = ", and measuring how a cost grows takes at least 4, the largest at least 4 times the smallest";
    const Change = enum { nothing, replaced, crashed, noisy, no_limit, allowed };
    for ([_]struct { sizes: []const u64, change: Change = .nothing, exit: u8, says: []const u8 = "", timed: ?[]const u8 = null }{
        .{ .sizes = &.{ 1024, 4096 }, .exit = 1, .says = "max_growth Linear cannot be checked. It has 2 sizes (1024, 4096)" ++ needs ++ ". Try [256, 512, 1024, 2048, 4096]." },
        .{ .sizes = &.{ 1000, 2000, 4000 }, .exit = 1, .says = "max_growth Linear cannot be checked. It has 3 sizes (1000, 2000, 4000)" ++ needs ++ ". Try [250, 500, 1000, 2000, 4000]." },
        .{ .sizes = &.{ 1000, 1100, 1200, 1300 }, .exit = 1, .says = "max_growth Linear cannot be checked. It has 4 sizes (1000, 1100, 1200, 1300)" ++ needs ++ ". Try [81, 162, 325, 650, 1300]." },
        .{ .sizes = &.{ 1, 2, 4, 8 }, .exit = 1, .says = "max_growth Linear cannot be checked. It has 4 sizes (1, 2, 4, 8)" ++ needs ++ ", not counting those up to 1. Try [2, 3, 5, 6, 8]." },
        .{ .sizes = &.{ 0, 1 }, .exit = 1, .says = "max_growth Linear cannot be checked. It has 2 sizes (0, 1)" ++ needs ++ ", not counting those up to 1." },
        .{ .sizes = &.{ 1000, 2000, 3000, 4000 }, .exit = 0, .says = "within max_growth Linear", .timed = "max_growth Linear is not judged: size: " },
        .{ .sizes = &.{ 1024, 4096 }, .change = .replaced, .exit = 0, .says = "max_growth Linear is not judged: size: it has 2 sizes (1024, 4096)" ++ needs ++ "; these measurements cannot rule out any growth rate" },
        // The case fails the bench, and the sizes are not blamed.
        .{ .sizes = &.{ 1000, 2000, 3000, 4000 }, .change = .crashed, .exit = 1, .says = "max_growth Linear is not judged: size: 1 of its cases gave no measurements" },
        .{ .sizes = &.{ 1000, 2000, 3000, 4000 }, .change = .noisy, .exit = 0, .says = "max_growth Linear is not judged: size: " },
        .{ .sizes = &.{ 1024, 4096 }, .change = .no_limit, .exit = 0 },
        .{ .sizes = &.{ 1024, 4096 }, .change = .allowed, .exit = 0, .says = "max_growth Linear cannot be checked. It has 2 sizes" },
    }) |case| for ([_]bool{ true, false }) |counted| {
        counters.available = counted;
        var w = try testSweep(arena, case.sizes, 1000);
        var o: Options = .{};
        var failed: usize = 0;
        switch (case.change) {
            .nothing => {},
            .replaced => w.sizes_replaced = true,
            .crashed => {
                w.cases[1].failed = "in run: [roc crashed] too large";
                failed = 1;
            },
            .noisy => for (w.cases, [_]f64{ 1, 3, 1.5, 4 }) |*c, factor| {
                c.cpu_ns *= factor;
                c.summary[1].median *= factor;
            },
            .no_limit => w.plan.max_growth = null,
            .allowed => o.fail_on.max_growth = false,
        }
        w.sizes_fault = try sizesFault(arena, &w);
        try axisGrowths(arena, &w);
        try judgeCeiling(arena, &w);
        const workloads = [_]Workload{w};
        errdefer std.log.err("{any} {t}, counted {}: {s}", .{ case.sizes, case.change, counted, w.ceiling.note });
        try std.testing.expectEqual(case.exit, exitCode(&workloads, failed, &o));
        try std.testing.expect(std.mem.startsWith(u8, w.ceiling.note, if (counted) case.says else case.timed orelse case.says));
        try std.testing.expect(!grewTooFast(&workloads, &o));
        try std.testing.expectEqual(std.mem.indexOf(u8, case.says, "cannot be checked") != null, w.ceiling.never);
        // A suite gives the same words.
        if (w.ceiling.never) try std.testing.expectEqualStrings(w.ceiling.note, (try failureReason(arena, &w)).?);
    };
}

test "the suggested sizes show a growth, and are not larger than the declared ones" {
    for (0..3000) |largest| {
        const sizes = suggestedSizes(largest);
        var numbers: [sizes.len]f64 = undefined;
        for (&numbers, sizes) |*number, size| number.* = @floatFromInt(size);
        try std.testing.expect(stats.enoughSizes(&numbers));
        try std.testing.expect(std.sort.isSorted(u64, &sizes, {}, std.sort.asc(u64)));
        try std.testing.expectEqual(@max(largest, 8), sizes[sizes.len - 1]);
    }
}

test "a grid is faulted only when none of its parameters shows a growth" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { nodes: []const u64, fault: ?[]const u8 }{
        .{ .nodes = &.{ 100, 200, 400, 800 }, .fault = null },
        .{ .nodes = &.{ 100, 200 }, .fault = "it has 2 values of nodes (100, 200 at density 2), and measuring how a cost grows takes at least 4, the largest at least 4 times the smallest" },
    }) |case| {
        var cases: std.ArrayList(Case) = .empty;
        for (case.nodes) |nodes| for ([_]u64{ 2, 3 }) |density| for ([_]u64{ 1, 2 }) |seed| {
            const params = try arena.dupe(cases_mod.Param, &.{ testParam("nodes", nodes), testParam("density", density) });
            try cases.append(arena, .{ .label = "", .group = try std.fmt.allocPrint(arena, "{d} {d}", .{ nodes, density }), .size = nodes, .seed = seed, .params = params, .bytes = &.{} });
        };
        const w: Workload = .{ .index = 0, .name = "grid", .kind = .workload, .cases = cases.items, .axis = "nodes" };
        const fault = try sizesFault(arena, &w);
        try std.testing.expectEqual(case.fault == null, fault == null);
        if (case.fault) |expected| {
            try std.testing.expectEqualStrings(expected, fault.?.why);
            try std.testing.expectEqualStrings(". Try these values of nodes: [12, 25, 50, 100, 200].", fault.?.advice);
        }
    }
}
