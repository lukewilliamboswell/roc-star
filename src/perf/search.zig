//! Per-input cost, worst-case input search and the `cost` command.
//!
//! Every kept input can be measured for one cost vector (`Costs`): retired
//! instructions, allocations, requested bytes, peak live bytes, bytes moved
//! by reallocation, stack depth and wall time. Three things use it:
//!
//! * budgets (budget.zig): an input over a limit is a failure;
//! * worst-case search, `explore --maximize=METRIC[,METRIC...]`: each new
//!   cost high-water mark is handed to libFuzzer as new coverage, so the
//!   input that reached it is kept and mutated further (PerfFuzz / SlowFuzz
//!   style), and the most expensive input per metric is saved under
//!   `.roc-star/worst/`;
//! * `TARGET cost PATH...`: measure saved inputs in-process.
//!
//! Options reach every process of a campaign (supervisor, exploration worker,
//! single-input workers, the searches of `minimize`) through the
//! `ROC_STAR_PERF` environment variable; see `configure`.

const std = @import("std");
const native = @import("../native.zig");
const builtin = @import("builtin");
const abi = @import("../roc_platform_abi.zig");
const counters = @import("counters.zig");
const budget = @import("budget.zig");
const agent = @import("agent.zig");
const commands = @import("../commands.zig");

// ---------------------------------------------------------------------------
// Metrics

pub const Metric = enum(u8) { instructions, allocs, alloc_bytes, peak_live_bytes, realloc_moved_bytes, stack_bytes, ns };
pub const metric_count = @typeInfo(Metric).@"enum".field_names.len;

pub fn metricFlag(m: Metric) []const u8 {
    return switch (m) {
        .instructions => "instructions",
        .allocs => "allocs",
        .alloc_bytes => "alloc-bytes",
        .peak_live_bytes => "peak-live-bytes",
        .realloc_moved_bytes => "realloc-moved-bytes",
        .stack_bytes => "stack-bytes",
        .ns => "ns",
    };
}

pub fn metricFromFlag(name: []const u8) ?Metric {
    inline for (@typeInfo(Metric).@"enum".field_names) |field| {
        const m = @field(Metric, field);
        if (std.mem.eql(u8, name, metricFlag(m)) or std.mem.eql(u8, name, field)) return m;
    }
    if (std.mem.eql(u8, name, "time")) return .ns;
    if (std.mem.eql(u8, name, "stack")) return .stack_bytes;
    return null;
}

/// Instructions vary by a fraction of a percent between runs of one input,
/// wall time by much more; every other metric is exact.
pub fn noisy(m: Metric) bool {
    return m == .instructions or m == .ns;
}

pub const Costs = struct {
    values: [metric_count]u64 = @splat(0),
    pub fn get(self: Costs, m: Metric) u64 {
        return self.values[@backingInt(m)];
    }
    fn set(self: *Costs, m: Metric, v: u64) void {
        self.values[@backingInt(m)] = v;
    }
};

// ---------------------------------------------------------------------------
// Measurement

/// True between `begin` and `end`: the host's allocator hooks report here.
pub var tracking = false;
var m_allocs: u64 = 0;
var m_bytes: u64 = 0;
var m_live: i64 = 0;
var m_peak: i64 = 0;
var m_moved: u64 = 0;

pub inline fn onAlloc(len: usize) void {
    m_allocs += 1;
    m_bytes += len;
    m_live += @intCast(len);
    if (m_live > m_peak) m_peak = m_live;
}

pub inline fn onDealloc(len: usize) void {
    m_live -= @intCast(len);
}

/// Both blocks are live while the bytes are copied, as in the observation
/// engine, so a peak can fall inside a reallocation.
pub inline fn onRealloc(old_len: usize, new_len: usize) void {
    m_allocs += 1;
    m_bytes += new_len;
    m_moved += @min(old_len, new_len);
    m_live += @intCast(new_len);
    if (m_live > m_peak) m_peak = m_live;
    m_live -= @intCast(old_len);
}

extern threadlocal var __sancov_lowest_stack: usize;

const nowNs = native.nowNs;
const nowMs = native.nowMs;

/// Whether any budget, search or command asked for measurement.
pub var enabled = false;
/// Instructions cost a syscall pair per input; read only when asked for.
var want_instructions = false;

pub const Measured = struct { status: u8, costs: Costs };

pub const Host = struct {
    run_roc: *const fn (abi.RocListWith(u8, false)) u8,
    make_input: *const fn ([]const u8) abi.RocListWith(u8, false),
    /// Reset per-input observation and goal state before a repeated run.
    reset: *const fn () void,
    /// The host's failure path: saves the input like a crash. Never returns.
    fail: *const fn () noreturn,
    target_name: *const fn (buffer: []u8) []const u8,
};
pub var host: ?Host = null;

/// One run of Roc with every metric measured. The frame of this function is
/// the stack boundary, so every caller measures stack depth identically.
pub noinline fn measuredRun(list: abi.RocListWith(u8, false)) Measured {
    const h = host.?;
    const boundary = @frameAddress();
    m_allocs = 0;
    m_bytes = 0;
    m_live = 0;
    m_peak = 0;
    m_moved = 0;
    __sancov_lowest_stack = std.math.maxInt(usize);
    tracking = true;
    var hw0: counters.Reading = .{};
    if (want_instructions) hw0 = counters.read();
    const t0 = nowNs();
    const status = h.run_roc(list);
    const t1 = nowNs();
    var hw: counters.Reading = .{};
    if (want_instructions) {
        hw = counters.delta(hw0, counters.read());
        if (!counters.available) fatal("hardware instruction counters became unavailable", .{});
    }
    tracking = false;
    const lowest = __sancov_lowest_stack;
    var costs: Costs = .{};
    costs.set(.instructions, hw.instructions);
    costs.set(.allocs, m_allocs);
    costs.set(.alloc_bytes, m_bytes);
    costs.set(.peak_live_bytes, @intCast(@max(m_peak, 0)));
    costs.set(.realloc_moved_bytes, m_moved);
    costs.set(.stack_bytes, if (lowest == std.math.maxInt(usize) or lowest > boundary) 0 else boundary - lowest);
    costs.set(.ns, t1 - t0);
    return .{ .status = status, .costs = costs };
}

/// Run the input again (from fresh observation state) and measure it.
pub fn rerun(input: []const u8) Measured {
    const h = host.?;
    h.reset();
    return measuredRun(h.make_input(input));
}

/// The fixed cost of `read; now; now; read` around an empty interval.
fn calibrate() void {
    counters.calibrate();
    if (!counters.available) return;
    counters.overhead = .{};
    var best: counters.Reading = .{ .instructions = std.math.maxInt(u64), .cycles = std.math.maxInt(u64) };
    for (0..200) |_| {
        const a = counters.read();
        const t0 = nowNs();
        const t1 = nowNs();
        std.mem.doNotOptimizeAway(t1 -% t0);
        const d = counters.delta(a, counters.read());
        best.instructions = @min(best.instructions, d.instructions);
        best.cycles = @min(best.cycles, d.cycles);
    }
    counters.overhead = best;
}

// Repeated runs must not change what libFuzzer reads as this input's
// coverage: the sancov counters are saved before and restored after.
extern "c" fn _dyld_get_image_header(image_index: u32) ?*const anyopaque;
extern "c" fn getsectiondata(mhp: *const anyopaque, segname: [*:0]const u8, sectname: [*:0]const u8, size: *c_ulong) ?[*]u8;

fn sancovCounters() []u8 {
    if (native.windows) return @import("capture.zig").sancov().counters;
    if (builtin.os.tag != .macos) return &.{};
    const header = _dyld_get_image_header(0) orelse return &.{};
    var size: c_ulong = 0;
    const ptr = getsectiondata(header, "__DATA", "__sancov_cntrs", &size) orelse return &.{};
    return ptr[0..size];
}
var coverage_saved: []u8 = &.{};

/// The minimum over `runs` runs (the first already taken) for the noisy
/// metrics; exact metrics keep the first run's values.
pub fn confirm(input: []const u8, first: Costs, runs: u32) Costs {
    const live = sancovCounters();
    if (coverage_saved.len != live.len) coverage_saved = std.heap.c_allocator.alloc(u8, live.len) catch &.{};
    const save = coverage_saved.len == live.len;
    if (save) @memcpy(coverage_saved, live);
    const best = least(input, first, runs, rerun);
    if (save) @memcpy(live, coverage_saved);
    return best;
}

fn least(input: []const u8, first: Costs, runs: u32, run: *const fn ([]const u8) Measured) Costs {
    var best = first;
    for (1..runs) |_| {
        const again = run(input).costs;
        inline for (.{ Metric.instructions, Metric.ns }) |m| best.set(m, @min(best.get(m), again.get(m)));
    }
    return best;
}

// ---------------------------------------------------------------------------
// Configuration

pub const Spec = struct { metric: Metric, per_byte: bool };
pub const max_specs = 2 * metric_count;
var specs: [max_specs]Spec = undefined;
var spec_count: usize = 0;
var per_byte_all = false;
var feedback = true;
var worst_dir: []const u8 = ".roc-star/worst";
var keep_cost: ?struct { spec: Spec, percent: u64 } = null;
var had_keep_cost: bool = false;
/// `--max-growth=METRIC:EXPONENT`: a complexity claim, judged at the end of
/// a worst-case search from the fit over the worst input of each size class.
var growth_claims: [metric_count]?f64 = @splat(null);
/// Told, at the end of a search, the metrics whose claim it could not judge.
pub var report_growth: ?*const fn (unjudged: []const u8) void = null;
/// How far the fitted exponent must exceed the claim, and how good the fit
/// must be, before a claim fails: fixed per-call overhead bends a log-log
/// fit, so a small excess is not evidence.
const growth_slack = 0.2;
const growth_min_r2 = 0.9;
const growth_min_classes = 6;
var progress_fd: c_int = 2;

const env_name = "ROC_STAR_PERF";

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    var buffer: [std.fs.max_path_bytes + 128]u8 = undefined;
    writeFd(2, "roc-star: ");
    writeFd(2, std.fmt.bufPrint(&buffer, fmt, args) catch "invalid performance option");
    writeFd(2, "\n");
    std.c._exit(2);
}

fn writeFd(fd: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = native.write(fd, left.ptr, left.len);
        if (n <= 0) return;
        left = left[@intCast(n)..];
    }
}

fn progress(comptime fmt: []const u8, args: anytype) void {
    var buffer: [2048]u8 = undefined;
    writeFd(progress_fd, std.fmt.bufPrint(&buffer, fmt, args) catch return);
}

fn addSpec(s: Spec) void {
    for (specs[0..spec_count]) |existing| if (existing.metric == s.metric and existing.per_byte == s.per_byte) return;
    if (spec_count == max_specs) return;
    specs[spec_count] = s;
    spec_count += 1;
}

fn parseSpecName(name: []const u8) ?Spec {
    if (std.mem.endsWith(u8, name, "-per-byte")) {
        return .{ .metric = metricFromFlag(name[0 .. name.len - "-per-byte".len]) orelse return null, .per_byte = true };
    }
    return .{ .metric = metricFromFlag(name) orelse return null, .per_byte = false };
}

/// One performance option. Returns false if `arg` is not one.
fn parseOption(arg: []const u8) bool {
    if (std.mem.startsWith(u8, arg, "--maximize=")) {
        var it = std.mem.splitScalar(u8, arg["--maximize=".len..], ',');
        while (it.next()) |name| {
            if (std.mem.eql(u8, name, "all")) {
                inline for (@typeInfo(Metric).@"enum".field_names) |field| addSpec(.{ .metric = @field(Metric, field), .per_byte = false });
                continue;
            }
            addSpec(parseSpecName(name) orelse fatal("unknown --maximize metric: {s} (one of instructions, allocs, alloc-bytes, peak-live-bytes, realloc-moved-bytes, stack-bytes, ns, each optionally with -per-byte, or all)", .{name}));
        }
        return true;
    }
    if (std.mem.startsWith(u8, arg, "--progress-fd=")) {
        progress_fd = std.fmt.parseInt(c_int, arg["--progress-fd=".len..], 10) catch 2;
        return true;
    }
    if (std.mem.eql(u8, arg, "--per-byte")) {
        per_byte_all = true;
        return true;
    }
    if (std.mem.startsWith(u8, arg, "--worst-dir=")) {
        worst_dir = arg["--worst-dir=".len..];
        if (worst_dir.len == 0) fatal("--worst-dir must not be empty", .{});
        return true;
    }
    if (std.mem.eql(u8, arg, "--cost-feedback=off")) {
        feedback = false;
        return true;
    }
    if (std.mem.eql(u8, arg, "--cost-feedback=on")) {
        feedback = true;
        return true;
    }
    if (std.mem.startsWith(u8, arg, "--per-byte-floor=")) {
        budget.per_byte_floor = budget.parsePerByteFloor(arg["--per-byte-floor=".len..]) catch fatal("invalid {s}", .{arg});
        return true;
    }
    if (std.mem.startsWith(u8, arg, "--max-growth=")) {
        const value = arg["--max-growth=".len..];
        const colon = std.mem.indexOfScalar(u8, value, ':') orelse fatal("--max-growth needs METRIC:EXPONENT, for example instructions:1", .{});
        const m = metricFromFlag(value[0..colon]) orelse fatal("unknown --max-growth metric: {s}", .{value[0..colon]});
        growth_claims[@backingInt(m)] = std.fmt.parseFloat(f64, value[colon + 1 ..]) catch fatal("invalid exponent in {s}", .{arg});
        addSpec(.{ .metric = m, .per_byte = false });
        return true;
    }
    if (std.mem.startsWith(u8, arg, "--keep-cost=")) {
        const value = arg["--keep-cost=".len..];
        const colon = std.mem.indexOfScalar(u8, value, ':');
        const name = if (colon) |c| value[0..c] else value;
        const percent = if (colon) |c| std.fmt.parseUnsigned(u64, std.mem.trimEnd(u8, value[c + 1 ..], "%"), 10) catch fatal("invalid {s}", .{arg}) else 90;
        if (percent == 0 or percent > 100) fatal("--keep-cost percentage must be 1 to 100", .{});
        keep_cost = .{ .spec = parseSpecName(name) orelse fatal("unknown --keep-cost metric: {s}", .{name}), .percent = percent };
        return true;
    }
    return budget.parseFlag(arg) catch |err| fatal("{s}: {s}", .{ arg, @errorName(err) });
}

var env_buffer: [4096]u8 = undefined;

/// The options as given, forwarded on the command line of every supervised
/// child (the supervisor starts children with an empty environment).
var forwarded: [64][]const u8 = undefined;
var forwarded_count: usize = 0;

fn forward(arg: []const u8) void {
    if (forwarded_count == forwarded.len) return;
    forwarded[forwarded_count] = arg;
    forwarded_count += 1;
}

pub fn forwardedArguments() []const []const u8 {
    return forwarded[0..forwarded_count];
}

pub fn hadKeepCost() bool {
    return had_keep_cost;
}

/// The argument of a worker that looks for a smaller failing input.
const minimize_step = @import("../minimize.zig").argument;

/// Remove performance options from argv and remember them for every child
/// process. A process started without them inherits the parent's through
/// `ROC_STAR_PERF`. Call before any other argument handling.
pub fn configure(argc: *c_int, argv: *[*][*:0]u8) void {
    var output: usize = 1;
    var found = false;
    var env_len: usize = 0;
    const count: usize = @intCast(argc.*);
    var i: usize = 1;
    while (i < count) : (i += 1) {
        const arg = std.mem.span(argv.*[i]);
        // `raw` passes native flags through untouched.
        if (i == 1 and std.mem.eql(u8, arg, "raw")) {
            for (i..count) |rest| {
                if (std.mem.startsWith(u8, std.mem.span(argv.*[rest]), minimize_step)) budget.noisy_margin = 0.01;
            }
            output = count;
            break;
        }
        if (std.mem.startsWith(u8, arg, minimize_step)) budget.noisy_margin = 0.01;
        if (parseOption(arg)) {
            found = true;
            forward(arg);
            if (env_len + arg.len + 1 < env_buffer.len) {
                @memcpy(env_buffer[env_len..][0..arg.len], arg);
                env_len += arg.len;
                env_buffer[env_len] = '\n';
                env_len += 1;
            }
        } else {
            argv.*[output] = argv.*[i];
            output += 1;
        }
    }
    argc.* = @intCast(output);
    if (found) {
        env_buffer[env_len] = 0;
        _ = setenv(env_name, @ptrCast(&env_buffer), 1);
    } else if (std.c.getenv(env_name)) |inherited| {
        var it = std.mem.splitScalar(u8, std.mem.span(inherited), '\n');
        while (it.next()) |arg| if (arg.len != 0) {
            if (parseOption(arg)) forward(arg);
        };
    }
    if (found and !judgesGrowth(argc.*, argv.*)) for (growth_claims) |claim| if (claim != null) {
        fatal("--max-growth is judged over the inputs of a search, so it works only with run, explore and suite", .{});
    };
    if (per_byte_all) {
        const n = spec_count;
        for (specs[0..n]) |s| if (!s.per_byte) addSpec(.{ .metric = s.metric, .per_byte = true });
    }
    refresh();
}

/// Whether this command searches for costly inputs, or belongs to a suite,
/// which reports a claim that it could not judge.
fn judgesGrowth(argc: c_int, argv: [*][*:0]u8) bool {
    if (argc < 2 or std.c.getenv("ROC_STAR_SUITE_REPORTER") != null) return true;
    const command = std.mem.span(argv[1]);
    return std.mem.startsWith(u8, command, "-") or std.mem.startsWith(u8, command, "__") or
        std.mem.eql(u8, command, "run") or std.mem.eql(u8, command, "explore");
}

/// Recompute what is measured after budgets change (declared budgets arrive
/// with the goal inventory, after `configure`).
pub fn refresh() void {
    enabled = budget.active() or spec_count != 0 or keep_cost != null;
    want_instructions = budget.needsInstructions();
    for (specs[0..spec_count]) |s| if (s.metric == .instructions) {
        want_instructions = true;
    };
    if (want_instructions) requireInstructionCounters();
}

fn requireInstructionCounters() void {
    if (counters.overhead.instructions == 0) calibrate();
    if (!counters.available) fatal("hardware instruction counters are unavailable", .{});
}

pub fn maximizing() bool {
    return spec_count != 0;
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// In the supervisor: let the exploration worker print search progress on
/// this terminal rather than only into the campaign log.
pub fn shareProgress() void {
    if (spec_count == 0 or native.windows) return;
    const fd = std.c.dup(2);
    if (fd < 0) return;
    const text = std.fmt.bufPrint(&progress_arg, "--progress-fd={d}", .{fd}) catch return;
    forward(text);
}
var progress_arg: [32]u8 = undefined;

// ---------------------------------------------------------------------------
// Budgets

/// Judge a kept input against every budget. A violation prints the finding
/// and takes the host's failure path.
pub fn enforce(input: []const u8, costs: Costs) void {
    if (!budget.active()) return;
    const violation = overBudget(input, costs, confirm) orelse return;
    flushWitnesses();
    var buffer: [512]u8 = undefined;
    writeFd(2, budget.describe(&buffer, violation));
    host.?.fail();
}

/// A noisy metric over budget is measured again and judged on the minimum of
/// `budget.confirm_runs` runs.
fn overBudget(input: []const u8, costs: Costs, again: *const fn ([]const u8, Costs, u32) Costs) ?budget.Violation {
    var violation = budget.check(costs, input.len) orelse return null;
    if (!noisy(violation.budget.metric)) return violation;
    violation = budget.check(again(input, costs, budget.confirm_runs), input.len) orelse return null;
    if (noisy(violation.budget.metric)) violation.runs = budget.confirm_runs;
    return violation;
}

test "a noisy cost is over its budget only when the least of five runs is" {
    const runs = struct {
        var times: []const u64 = &.{};
        var used: usize = 0;

        fn next(_: []const u8) Measured {
            var costs: Costs = .{};
            costs.set(.ns, times[used]);
            used += 1;
            return .{ .status = 0, .costs = costs };
        }

        fn again(input: []const u8, first: Costs, count: u32) Costs {
            return least(input, first, count, next);
        }

        fn judge(metric: Metric, first: u64, later: []const u64) ?budget.Violation {
            times = later;
            used = 0;
            var costs: Costs = .{};
            costs.set(metric, first);
            return overBudget("input", costs, again);
        }
    };
    const saved = budget.count;
    defer budget.count = saved;
    budget.count = 0;
    try budget.addDeclared(.ns, false, 500);
    try budget.addDeclared(.allocs, false, 10);

    // One run within the limit is enough, and the fifth still counts.
    try std.testing.expect(runs.judge(.ns, 900, &.{ 800, 700, 600, 500 }) == null);
    try std.testing.expectEqual(4, runs.used);

    // A sixth is never asked for.
    const over = runs.judge(.ns, 900, &.{ 800, 501, 600, 700, 1 }).?;
    try std.testing.expectEqual(501, over.measured);
    var text: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, budget.describe(&text, over), "minimum of 5 runs") != null);

    // Within the limit, and for an exact metric, the first run decides.
    try std.testing.expect(runs.judge(.ns, 500, &.{}) == null);
    const exact = runs.judge(.allocs, 11, &.{}).?;
    try std.testing.expect(std.mem.indexOf(u8, budget.describe(&text, exact), "minimum") == null);
}

// ---------------------------------------------------------------------------
// Keep-cost minimization

/// `minimize INPUT OUTPUT --keep-cost=METRIC[:PERCENT]`: turn "still at
/// least PERCENT of the original cost" into a budget the minimizer's
/// re-executions fail on, so the search for a smaller input goes on
/// while keeping it expensive. Runs in the supervisor before dispatch.
pub fn isBudgetFlagFor(arg: []const u8, metric: Metric, per_byte: bool) bool {
    if (!std.mem.startsWith(u8, arg, "--max-")) return false;
    const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return false;
    var name = arg["--max-".len..eq];
    var arg_per_byte = false;
    if (std.mem.endsWith(u8, name, "-per-byte")) {
        arg_per_byte = true;
        name = name[0 .. name.len - "-per-byte".len];
    }
    const arg_metric = metricFromFlag(name) orelse return false;
    return arg_metric == metric and arg_per_byte == per_byte;
}

/// Filter inherited/CLI options before appending the derived `--keep-cost`
/// budget, copying kept entries into `out_buf` so rewriting `env_buffer`
/// never aliases slices in `existing`.
pub fn mergeKeepCostFlags(
    existing: []const []const u8,
    metric: Metric,
    per_byte: bool,
    derived_flag: []const u8,
    out_buf: []u8,
    out_args: [][]const u8,
) error{ TooManyOptions, OptionBufferTooSmall }!struct { text: [:0]u8, count: usize } {
    var scratch: [4096]u8 = undefined;
    var scratch_len: usize = 0;
    var offsets: [64]usize = undefined;
    var lengths: [64]usize = undefined;
    var count: usize = 0;

    for (existing) |arg| {
        if (std.mem.startsWith(u8, arg, "--keep-cost=")) continue;
        if (isBudgetFlagFor(arg, metric, per_byte)) continue;
        if (count >= offsets.len or count >= out_args.len) return error.TooManyOptions;
        if (scratch_len + arg.len + 1 >= scratch.len) return error.OptionBufferTooSmall;
        offsets[count] = scratch_len;
        lengths[count] = arg.len;
        @memcpy(scratch[scratch_len..][0..arg.len], arg);
        scratch_len += arg.len;
        scratch[scratch_len] = '\n';
        scratch_len += 1;
        count += 1;
    }

    if (count >= out_args.len) return error.TooManyOptions;
    if (scratch_len + derived_flag.len + 1 >= out_buf.len) return error.OptionBufferTooSmall;
    @memcpy(out_buf[0..scratch_len], scratch[0..scratch_len]);
    const derived_offset = scratch_len;
    @memcpy(out_buf[derived_offset..][0..derived_flag.len], derived_flag);
    var total_len = derived_offset + derived_flag.len;
    out_buf[total_len] = '\n';
    total_len += 1;
    out_buf[total_len] = 0;

    for (0..count) |i| {
        out_args[i] = out_buf[offsets[i]..][0..lengths[i]];
    }
    out_args[count] = out_buf[derived_offset..][0..derived_flag.len];
    count += 1;

    return .{ .text = out_buf[0..total_len :0], .count = count };
}

pub fn prepareKeepCost(argc: c_int, argv: [*][*:0]u8) void {
    const kc = keep_cost orelse return;
    if (argc < 3 or !std.mem.eql(u8, std.mem.span(argv[1]), "minimize")) fatal("--keep-cost applies only to minimize", .{});
    const path = std.mem.span(argv[2]);
    const bytes = readFile(std.heap.c_allocator, path) catch |err| fatal("cannot read {s}: {s}", .{ path, @errorName(err) });
    want_instructions = want_instructions or kc.spec.metric == .instructions;
    if (want_instructions) requireInstructionCounters();
    const first = rerun(bytes);
    if (first.status != 0) fatal("{s} is rejected by the target; a rejected input has no cost to keep", .{path});
    const costs = confirm(bytes, first.costs, 7);
    const b0: budget.Budget = .{ .metric = kc.spec.metric, .per_byte = kc.spec.per_byte, .limit = 0, .source = .command_line };
    const original = budget.value(b0, costs, bytes.len);
    const keep = original * @as(f64, @floatFromInt(kc.percent)) / 100.0;
    const limit: u64 = @intFromFloat(@max(@ceil(keep) - 1, 0));
    var flag_buffer: [128]u8 = undefined;
    const flag = budget.flag(&flag_buffer, .{ .metric = kc.spec.metric, .per_byte = kc.spec.per_byte, .limit = limit, .source = .command_line });
    progress("roc-star minimize: {s} costs {d:.1} {s}{s} ({d} bytes); keeping inputs that cost at least {d:.1} ({d}%), as the budget {s}\n", .{ path, original, metricFlag(kc.spec.metric), if (kc.spec.per_byte) " per byte" else "", bytes.len, keep, kc.percent, flag });
    // Preserve non-conflicting options (e.g. --per-byte-floor, other --max-*
    // limits, --max-growth) while dropping --keep-cost and any prior limit on
    // the exact (metric, per_byte) pair being replaced.
    const merged = mergeKeepCostFlags(
        forwarded[0..forwarded_count],
        kc.spec.metric,
        kc.spec.per_byte,
        flag,
        &env_buffer,
        &forwarded,
    ) catch |err| switch (err) {
        error.TooManyOptions => fatal("too many performance options to forward", .{}),
        error.OptionBufferTooSmall => fatal("performance options exceed {d} bytes", .{env_buffer.len}),
    };
    _ = setenv(env_name, merged.text.ptr, 1);
    forwarded_count = merged.count;
    had_keep_cost = true;
    keep_cost = null;
}

test "an attempt to make an input smaller is judged with the margin after `raw` as well" {
    defer budget.noisy_margin = 0;
    for ([_]bool{ false, true }) |native_mode| {
        budget.noisy_margin = 0;
        var args = [_][*:0]u8{ @constCast("target"), @constCast("raw"), @constCast("-timeout=1"), @constCast(minimize_step ++ "file") };
        if (!native_mode) args[1] = @constCast("-runs=1");
        var argc: c_int = args.len;
        var argv: [*][*:0]u8 = &args;
        configure(&argc, &argv);
        try std.testing.expectEqual(@as(f64, 0.01), budget.noisy_margin);
        try std.testing.expectEqual(@as(c_int, args.len), argc);
    }
}

test "mergeKeepCostFlags preserves non-conflicting flags and drops aliasing" {
    var buf: [4096]u8 = undefined;
    var args: [64][]const u8 = undefined;
    const initial = "--keep-cost=instructions-per-byte:90\n--per-byte-floor=64\n--max-allocs=200\n--max-instructions-per-byte=50\n--max-instructions=5000\n--max-growth=instructions:1\n";
    @memcpy(buf[0..initial.len], initial);
    buf[initial.len] = 0;
    var existing: [6][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, buf[0..initial.len], '\n');
    var n: usize = 0;
    while (it.next()) |line| {
        if (line.len == 0) continue;
        existing[n] = line;
        n += 1;
    }
    const merged = try mergeKeepCostFlags(existing[0..n], .instructions, true, "--max-instructions-per-byte=123", &buf, &args);
    try std.testing.expectEqual(@as(usize, 5), merged.count);
    try std.testing.expectEqualStrings("--per-byte-floor=64", args[0]);
    try std.testing.expectEqualStrings("--max-allocs=200", args[1]);
    try std.testing.expectEqualStrings("--max-instructions=5000", args[2]);
    try std.testing.expectEqualStrings("--max-growth=instructions:1", args[3]);
    try std.testing.expectEqualStrings("--max-instructions-per-byte=123", args[4]);
    try std.testing.expectEqualStrings("--per-byte-floor=64\n--max-allocs=200\n--max-instructions=5000\n--max-growth=instructions:1\n--max-instructions-per-byte=123\n", merged.text);
}

extern "c" fn ferror(file: *std.c.FILE) c_int;

fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const file = native.fopen(path_z.ptr, "rb") orelse return error.CannotReadFile;
    defer _ = std.c.fclose(file);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    var chunk: [65536]u8 = undefined;
    while (true) {
        const n = std.c.fread(&chunk, 1, chunk.len, file);
        if (n == 0) break;
        try bytes.appendSlice(allocator, chunk[0..n]);
        if (bytes.items.len > 2 * 1024 * 1024) return error.FileTooBig;
    }
    if (ferror(file) != 0) return error.CannotReadFile;
    return bytes.toOwnedSlice(allocator);
}

fn writeAtomic(path: []const u8, bytes: []const u8) void {
    var tmp_buffer: [4200]u8 = undefined;
    var path_buffer: [4200]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&tmp_buffer, "{s}.tmp-{d}", .{ path, native.getpid() }, 0) catch return;
    const dest = std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{path}, 0) catch return;
    const file = native.fopen(tmp.ptr, "wb") orelse return;
    const ok = std.c.fwrite(bytes.ptr, 1, bytes.len, file) == bytes.len;
    if (std.c.fclose(file) != 0 or !ok) {
        _ = native.unlink(tmp.ptr);
        return;
    }
    if (native.replace(tmp.ptr, dest.ptr) != 0) _ = native.unlink(tmp.ptr);
}

fn io() std.Io {
    std.Io.Threaded.global_single_threaded.allocator = std.heap.c_allocator;
    return std.Io.Threaded.global_single_threaded.io();
}

// ---------------------------------------------------------------------------
// Worst-case search

/// Relative step a cost must climb over the last kept high-water mark before
/// the input counts as new coverage. Witnesses still record every increase.
fn feedbackStep(m: Metric) f64 {
    return switch (m) {
        .instructions => 1.0 / 32.0,
        .ns => 1.0 / 4.0,
        else => 1.0 / 64.0,
    };
}

/// Coverage slots per spec: each kept improvement takes the next one, so it
/// is a feature libFuzzer has never seen.
const slots_per_spec = 1024;
var slot_counters: [max_specs * slots_per_spec]u8 = @splat(0);
var slot_pcs: [max_specs * slots_per_spec][2]usize = undefined;
var slot_set: [max_specs]?usize = @splat(null);
extern "c" fn __sanitizer_cov_8bit_counters_init(start: [*]u8, stop: [*]u8) void;
extern "c" fn __sanitizer_cov_pcs_init(begin: [*]const usize, end: [*]const usize) void;

/// Quarter-octave size classes: the worst input of each class gives the
/// worst-case growth curve the scaling estimate is fitted to.
const size_classes = 4 * 22;
fn sizeClass(len: usize) usize {
    if (len <= 1) return 0;
    const l: f64 = @floatFromInt(len);
    return @min(size_classes - 1, @as(usize, @intFromFloat(4.0 * std.math.log2(l))));
}

const Improvement = struct { exec: u64, seconds: f64, cost: f64, input_length: usize };

const State = struct {
    best: f64 = -1,
    best_costs: Costs = .{},
    best_input: std.ArrayList(u8) = .empty,
    best_exec: u64 = 0,
    best_ms: u64 = 0,
    threshold: f64 = 0,
    next_slot: usize = 0,
    kept: u64 = 0,
    dirty: bool = false,
    last_write_ms: u64 = 0,
    last_print_ms: u64 = 0,
    printed: f64 = 0,
    history: std.ArrayList(Improvement) = .empty,
    class_seen: [size_classes]bool = @splat(false),
    class_cost: [size_classes]f64 = @splat(0),
    class_len: [size_classes]usize = @splat(0),
};
var states: [max_specs]State = @splat(.{});

const Sample = struct { len: usize, costs: Costs };
const reservoir_size = 8192;
var reservoir: [reservoir_size]Sample = undefined;
var reservoir_len: usize = 0;
var rng = std.Random.DefaultPrng.init(0x5eed);

var searching = false;
var suite_frontier = false;
var start_ms: u64 = 0;
var execs: u64 = 0;
var confirmations: u64 = 0;
var target_name_buffer: [256]u8 = undefined;
var target_name: []const u8 = "";

fn specName(buffer: []u8, s: Spec) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}{s}", .{ metricFlag(s.metric), if (s.per_byte) "-per-byte" else "" }) catch "";
}

fn specValue(s: Spec, costs: Costs, len: usize) f64 {
    return budget.value(.{ .metric = s.metric, .per_byte = s.per_byte, .limit = 0, .source = .command_line }, costs, len);
}

extern "c" fn atexit(f: *const fn () callconv(.c) void) c_int;

/// In the exploration process, before libFuzzer reads the corpus: register
/// the feedback counters, seed the corpus with the previous worst inputs and
/// arrange the end-of-search summary.
pub fn startSearch(corpus: []const u8) void {
    suite_frontier = std.c.getenv("ROC_STAR_SUITE_REPORTER") != null;
    if (suite_frontier) for (budget.list[0..budget.count]) |b| addSpec(.{ .metric = b.metric, .per_byte = b.per_byte });
    if (spec_count == 0) return;
    searching = true;
    start_ms = nowMs();
    if (host) |h| target_name = h.target_name(&target_name_buffer);
    std.Io.Dir.createDirPath(.cwd(), io(), worst_dir) catch fatal("cannot create {s}", .{worst_dir});
    // A previous campaign's witnesses resume the search where it stopped.
    for (specs[0..spec_count]) |s| {
        var name_buffer: [64]u8 = undefined;
        var path_buffer: [4200]u8 = undefined;
        var seed_buffer: [4200]u8 = undefined;
        const name = specName(&name_buffer, s);
        const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ worst_dir, name }) catch continue;
        const bytes = readFile(std.heap.c_allocator, path) catch continue;
        defer std.heap.c_allocator.free(bytes);
        const seed = std.fmt.bufPrint(&seed_buffer, "{s}/worst-{s}", .{ corpus, name }) catch continue;
        writeAtomic(seed, bytes);
    }
    if (feedback) {
        const n = spec_count * slots_per_spec;
        for (slot_pcs[0..n], 0..) |*entry, index| entry.* = .{ @intFromPtr(&slot_counters[index]), @intFromBool(index % slots_per_spec == 0) };
        const pcs: [*]const usize = @ptrCast(&slot_pcs);
        __sanitizer_cov_8bit_counters_init(&slot_counters, @as([*]u8, &slot_counters) + n);
        __sanitizer_cov_pcs_init(pcs, pcs + 2 * n);
    }
    var list_buffer: [512]u8 = undefined;
    var used: usize = 0;
    for (specs[0..spec_count], 0..) |s, i| {
        var name_buffer: [64]u8 = undefined;
        const text = std.fmt.bufPrint(list_buffer[used..], "{s}{s}", .{ if (i == 0) "" else ", ", specName(&name_buffer, s) }) catch break;
        used += text.len;
    }
    progress("[roc-star worst] searching for the most expensive input: {s}; cost feedback {s}; witnesses in {s}/\n", .{ list_buffer[0..used], if (feedback) "on" else "off (observing only)", worst_dir });
    for (specs[0..spec_count]) |s| if (s.metric == .ns) {
        progress("[roc-star worst] warning: ns is wall time; it varies with machine load by far more than the search step, so its witnesses and growth estimates are indicative only. Prefer instructions.\n", .{});
        break;
    };
    _ = atexit(&summaryAtExit);
}

fn clearSlots() void {
    for (&slot_set) |*s| if (s.*) |index| {
        slot_counters[index] = 0;
        s.* = null;
    };
}

/// After each kept input of the exploration process.
pub fn observe(input: []const u8, costs: Costs) void {
    observeWith(input, costs, confirm);
}

fn observeWith(input: []const u8, costs: Costs, again: *const fn ([]const u8, Costs, u32) Costs) void {
    if (!searching) return;
    clearSlots();
    execs += 1;
    const len = input.len;
    if (reservoir_len < reservoir_size) {
        reservoir[reservoir_len] = .{ .len = len, .costs = costs };
        reservoir_len += 1;
    } else {
        const j = rng.random().uintLessThan(u64, execs);
        if (j < reservoir_size) reservoir[@intCast(j)] = .{ .len = len, .costs = costs };
    }
    var confirmed: ?Costs = null;
    const now = nowMs();
    for (specs[0..spec_count], 0..) |s, i| {
        const st = &states[i];
        var v = specValue(s, costs, len);
        if (!s.per_byte or suite_frontier) {
            const c = sizeClass(len);
            var class_value = v;
            if (suite_frontier and v > st.class_cost[c] and noisy(s.metric)) {
                if (confirmed == null) {
                    confirmed = again(input, costs, 3);
                    confirmations += 1;
                }
                class_value = specValue(s, confirmed.?, len);
            }
            if (!st.class_seen[c] or class_value > st.class_cost[c]) {
                st.class_seen[c] = true;
                st.class_cost[c] = class_value;
                st.class_len[c] = len;
                if (suite_frontier) {
                    var path_buffer: [4200]u8 = undefined;
                    if (frontierPath(&path_buffer, s, c)) |path| writeAtomic(path, input);
                }
            }
        }
        if (!(v > st.best) and !(feedback and v >= st.threshold)) continue;
        var used = costs;
        if (noisy(s.metric)) {
            if (confirmed == null) {
                confirmed = again(input, costs, 3);
                confirmations += 1;
            }
            used = confirmed.?;
            v = specValue(s, used, len);
        }
        if (v > st.best) {
            st.best = v;
            st.best_costs = used;
            st.best_input.clearRetainingCapacity();
            st.best_input.appendSlice(std.heap.c_allocator, input) catch {};
            st.best_exec = execs;
            st.best_ms = now - start_ms;
            st.dirty = true;
            if (st.history.items.len < 4096) st.history.append(std.heap.c_allocator, .{ .exec = execs, .seconds = @as(f64, @floatFromInt(now - start_ms)) / 1000.0, .cost = v, .input_length = len }) catch {};
            if (now - st.last_write_ms >= 250) writeWitness(i);
            if (now - st.last_print_ms >= 1000 and v > st.printed * 1.05) {
                st.last_print_ms = now;
                st.printed = v;
                printBest(i, "new maximum");
            }
        }
        if (feedback and v >= st.threshold and st.next_slot < slots_per_spec) {
            const index = i * slots_per_spec + st.next_slot;
            slot_counters[index] = 1;
            slot_set[i] = index;
            st.next_slot += 1;
            st.kept += 1;
            const step = feedbackStep(s.metric);
            st.threshold = if (s.per_byte or noisy(s.metric)) v * (1 + step) else @max(v + 1, v * (1 + step));
        }
    }
}

test "without cost feedback a dearer input is recorded and does not steer" {
    const noConfirm = struct {
        fn call(_: []const u8, _: Costs, _: u32) Costs {
            unreachable;
        }
    }.call;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const before = .{ worst_dir, feedback, spec_count, specs[0], searching };
    worst_dir = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer {
        std.testing.allocator.free(@as([:0]const u8, @ptrCast(worst_dir)));
        worst_dir, feedback, spec_count, specs[0], searching = before;
        reservoir_len = 0;
        execs = 0;
    }
    specs[0] = .{ .metric = .allocs, .per_byte = false };
    spec_count = 1;
    searching = true;
    for ([_]bool{ false, true }) |steers| {
        feedback = steers;
        states[0] = .{ .printed = std.math.inf(f64) };
        for ([_]u64{ 5, 3, 9 }, [_]bool{ true, false, true }) |allocs, dearer| {
            var costs: Costs = .{};
            costs.set(.allocs, allocs);
            observeWith("input", costs, noConfirm);
            // A slot that is set is what libFuzzer sees as new coverage.
            try std.testing.expectEqual(steers and dearer, std.mem.indexOfScalar(u8, &slot_counters, 1) != null);
        }
        try std.testing.expectEqual(9, states[0].best);
        clearSlots();
        states[0].best_input.deinit(std.heap.c_allocator);
        states[0].history.deinit(std.heap.c_allocator);
        states[0] = .{};
    }
}

fn printBest(i: usize, label: []const u8) void {
    const s = specs[i];
    const st = &states[i];
    var name_buffer: [64]u8 = undefined;
    const len = st.best_input.items.len;
    progress("[roc-star worst] {s} {s}: {d:.1} for a {d}-byte input ({d:.1} per byte) at {d:.1} s, input {d}\n", .{
        specName(&name_buffer, s),                                                label,                                        st.best,      len,
        specValue(.{ .metric = s.metric, .per_byte = true }, st.best_costs, len), @as(f64, @floatFromInt(st.best_ms)) / 1000.0, st.best_exec,
    });
}

const CostsJson = struct {
    instructions: ?u64,
    allocs: u64,
    alloc_bytes: u64,
    peak_live_bytes: u64,
    realloc_moved_bytes: u64,
    stack_bytes: u64,
    ns: u64,
};

fn costsJson(c: Costs) CostsJson {
    return .{
        .instructions = if (want_instructions) c.get(.instructions) else null,
        .allocs = c.get(.allocs),
        .alloc_bytes = c.get(.alloc_bytes),
        .peak_live_bytes = c.get(.peak_live_bytes),
        .realloc_moved_bytes = c.get(.realloc_moved_bytes),
        .stack_bytes = c.get(.stack_bytes),
        .ns = c.get(.ns),
    };
}

const WitnessJson = struct {
    format: []const u8 = "roc-star-worst/0",
    target: []const u8,
    metric: []const u8,
    per_byte: bool,
    per_byte_floor: u64,
    cost: f64,
    measurement: []const u8,
    input: []const u8,
    input_length: usize,
    input_sha256: []const u8,
    costs: CostsJson,
    found_at_input: u64,
    found_at_seconds: f64,
    feedback: bool,
    kept_for_cost: u64,
    history: []const Improvement,
};

fn writeWitness(i: usize) void {
    const s = specs[i];
    const st = &states[i];
    st.last_write_ms = nowMs();
    st.dirty = false;
    var name_buffer: [64]u8 = undefined;
    var path_buffer: [4200]u8 = undefined;
    var json_path_buffer: [4200]u8 = undefined;
    const name = specName(&name_buffer, s);
    const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ worst_dir, name }) catch return;
    const json_path = std.fmt.bufPrint(&json_path_buffer, "{s}/{s}.json", .{ worst_dir, name }) catch return;
    writeAtomic(path, st.best_input.items);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(st.best_input.items, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const record: WitnessJson = .{
        .target = target_name,
        .metric = metricFlag(s.metric),
        .per_byte = s.per_byte,
        .per_byte_floor = budget.per_byte_floor,
        .cost = st.best,
        .measurement = if (noisy(s.metric)) "minimum of 3 runs" else "exact",
        .input = path,
        .input_length = st.best_input.items.len,
        .input_sha256 = &hex,
        .costs = costsJson(st.best_costs),
        .found_at_input = st.best_exec,
        .found_at_seconds = @as(f64, @floatFromInt(st.best_ms)) / 1000.0,
        .feedback = feedback,
        .kept_for_cost = st.kept,
        .history = st.history.items,
    };
    const bytes = std.json.Stringify.valueAlloc(std.heap.c_allocator, record, .{}) catch return;
    defer std.heap.c_allocator.free(bytes);
    writeAtomic(json_path, bytes);
}

/// Save every witness that changed since it was last written.
pub fn flushWitnesses() void {
    if (!searching) return;
    for (0..spec_count) |i| if (states[i].dirty) writeWitness(i);
}

// ---------------------------------------------------------------------------
// Summary

pub const Fit = struct { exponent: f64, r2: f64, points: usize };

/// Least-squares fit of log(value) against log(size) over positive points;
/// needs 5 points and a 4x spread of sizes. (Same rule as model.zig `fit`.)
pub fn fit(sizes: []const f64, values: []const f64) ?Fit {
    var n: f64 = 0;
    var sx: f64 = 0;
    var sy: f64 = 0;
    var sxx: f64 = 0;
    var sxy: f64 = 0;
    var syy: f64 = 0;
    var min_size: f64 = std.math.inf(f64);
    var max_size: f64 = 0;
    for (sizes, values) |size, v| {
        if (size <= 0 or v <= 0) continue;
        const x = @log(size);
        const y = @log(v);
        n += 1;
        sx += x;
        sy += y;
        sxx += x * x;
        sxy += x * y;
        syy += y * y;
        min_size = @min(min_size, size);
        max_size = @max(max_size, size);
    }
    if (n < 5 or max_size < 4 * min_size) return null;
    const vx = n * sxx - sx * sx;
    const vy = n * syy - sy * sy;
    if (vx <= 1e-9 * n * n or vy <= 1e-9 * n * n) return null;
    const slope = (n * sxy - sx * sy) / vx;
    const r2 = ((n * sxy - sx * sy) * (n * sxy - sx * sy)) / (vx * vy);
    if (!std.math.isFinite(slope) or !std.math.isFinite(r2)) return null;
    return .{ .exponent = slope, .r2 = r2, .points = @intFromFloat(n) };
}

/// The fit over the worst input of each size class, using only classes of
/// at least `min_len` bytes so fixed per-call overhead does not flatten it.
fn worstCaseFit(st: *const State, min_len: usize) ?Fit {
    var sizes: [size_classes]f64 = undefined;
    var values: [size_classes]f64 = undefined;
    var n: usize = 0;
    for (st.class_cost, st.class_len) |c, l| {
        if (c <= 0 or l < min_len) continue;
        sizes[n] = @floatFromInt(l);
        values[n] = c;
        n += 1;
    }
    return fit(sizes[0..n], values[0..n]);
}

fn lessF64(_: void, a: f64, b: f64) bool {
    return a < b;
}

const SummaryEntry = struct {
    metric: []const u8,
    per_byte: bool,
    per_byte_floor: u64,
    budget_limit: ?u64,
    worst: f64,
    input: []const u8,
    input_length: usize,
    cost_per_byte: f64,
    median: f64,
    worst_over_median: ?f64,
    found_at_seconds: f64,
    improvements: usize,
    kept_for_cost: u64,
    worst_case_exponent: ?Fit,
    typical_exponent: ?Fit,
    growth_claim: ?f64,
    growth_claim_holds: ?bool,
    /// The worst input of each quarter-octave size class: the points the
    /// worst-case exponent is fitted to.
    worst_by_size: []const SizePoint,
};
const SizePoint = struct {
    input_length: usize,
    cost: f64,
    typical_median: ?f64 = null,
    input: ?[]const u8 = null,
};

fn frontierPath(buffer: []u8, spec: Spec, class: usize) ?[]const u8 {
    var name: [64]u8 = undefined;
    return std.fmt.bufPrint(buffer, "{s}/{s}.class-{d}.bin", .{ worst_dir, specName(&name, spec), class }) catch null;
}

fn ceiling(spec: Spec) ?u64 {
    for (budget.list[0..budget.count]) |b| {
        if (b.metric == spec.metric and b.per_byte == spec.per_byte) return b.limit;
    }
    return null;
}

const SummaryJson = struct {
    format: []const u8 = "roc-star-worst-summary/0",
    target: []const u8,
    inputs: u64,
    seconds: f64,
    feedback: bool,
    confirmations: u64,
    sampled_inputs: usize,
    entries: []const SummaryEntry,
};

fn reportGrowth(unjudged: [metric_count]?f64) void {
    const report = report_growth orelse return;
    var buffer: [160]u8 = undefined;
    var used: usize = 0;
    inline for (@typeInfo(Metric).@"enum".field_names) |field| {
        const m = @field(Metric, field);
        if (unjudged[@backingInt(m)] != null) {
            const text = std.fmt.bufPrint(buffer[used..], "{s}{s}", .{ if (used == 0) "" else ", ", metricFlag(m) }) catch "";
            used += text.len;
        }
    }
    report(buffer[0..used]);
}

fn summaryAtExit() callconv(.c) void {
    if (!searching) return;
    flushWitnesses();
    searching = false;
    const gpa = std.heap.c_allocator;
    const elapsed = @as(f64, @floatFromInt(nowMs() - start_ms)) / 1000.0;
    var entries: std.ArrayList(SummaryEntry) = .empty;
    var claim_failed = false;
    var claim_buffer: [512]u8 = undefined;
    var claim_message: []const u8 = "";
    progress("[roc-star worst] summary after {d} kept inputs in {d:.1} s (cost feedback {s}):\n", .{ execs, elapsed, if (feedback) "on" else "off" });
    const values = gpa.alloc(f64, reservoir_len) catch return;
    const sizes = gpa.alloc(f64, reservoir_len) catch return;
    var unjudged = growth_claims;
    defer reportGrowth(unjudged);
    for (specs[0..spec_count], 0..) |s, i| {
        const st = &states[i];
        if (st.best < 0) continue;
        for (reservoir[0..reservoir_len], 0..) |sample, k| {
            values[k] = specValue(s, sample.costs, sample.len);
            sizes[k] = @floatFromInt(sample.len);
        }
        const typical = if (s.per_byte) null else fit(sizes, values);
        std.mem.sort(f64, values, {}, lessF64);
        const median = if (reservoir_len == 0) 0 else values[reservoir_len / 2];
        const worst_fit = if (s.per_byte) null else worstCaseFit(st, 16);
        var name_buffer: [64]u8 = undefined;
        var path_buffer: [4200]u8 = undefined;
        const name = specName(&name_buffer, s);
        const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ worst_dir, name }) catch "";
        const len = st.best_input.items.len;
        const per_byte = specValue(.{ .metric = s.metric, .per_byte = true }, st.best_costs, len);
        const ratio: ?f64 = if (median > 0) st.best / median else null;
        progress("  {s}: worst {d:.1} ({d} bytes, {d:.1} per byte) found at {d:.1} s after {d} improvements; median {d:.1}", .{ name, st.best, len, per_byte, @as(f64, @floatFromInt(st.best_ms)) / 1000.0, st.history.items.len, median });
        if (ratio) |r| progress(", {d:.1}x the median", .{r});
        progress("\n    witness {s}\n", .{path});
        if (worst_fit) |f| {
            progress("    worst case grows as size^{d:.2} (r2 {d:.2}, {d} size classes){s}\n", .{ f.exponent, f.r2, f.points, if (f.exponent > 1.3 and f.r2 > 0.8) ": faster than linear" else "" });
        }
        if (typical) |f| progress("    typical input grows as size^{d:.2} (r2 {d:.2}, {d} sampled inputs)\n", .{ f.exponent, f.r2, f.points });
        const claim = if (s.per_byte) null else growth_claims[@backingInt(s.metric)];
        var holds: ?bool = null;
        if (claim) |c| {
            if (worst_fit) |f| {
                if (f.points >= growth_min_classes and f.r2 >= growth_min_r2) {
                    holds = f.exponent <= c + growth_slack;
                    if (!holds.?) {
                        claim_failed = true;
                        claim_message = std.fmt.bufPrint(&claim_buffer, "[roc-star budget exceeded] growth of {s}: the worst input of each size grows as size^{d:.2} (r2 {d:.2}, {d} size classes), claimed at most size^{d:.2} (--max-growth={s}:{d}); witness {s} ({d} bytes), points in {s}/summary.json\n", .{ metricFlag(s.metric), f.exponent, f.r2, f.points, c, metricFlag(s.metric), c, path, len, worst_dir }) catch "[roc-star budget exceeded] growth\n";
                    }
                }
            }
            progress("    growth claim size^{d:.2}: {s}\n", .{ c, if (holds) |h| (if (h) "holds" else "FAILS") else "not judged (too few size classes or a poor fit)" });
        }
        if (holds != null) unjudged[@backingInt(s.metric)] = null;
        var points: std.ArrayList(SizePoint) = .empty;
        if (!s.per_byte or suite_frontier) for (st.class_cost, st.class_len, st.class_seen, 0..) |c, l, seen, class| {
            if (!seen or (!suite_frontier and c == 0)) continue;
            var typical_median: ?f64 = null;
            var input: ?[]const u8 = null;
            if (suite_frontier) {
                var n: usize = 0;
                for (reservoir[0..reservoir_len]) |sample| {
                    if (sizeClass(sample.len) != class) continue;
                    values[n] = specValue(s, sample.costs, sample.len);
                    n += 1;
                }
                std.mem.sort(f64, values[0..n], {}, lessF64);
                if (n != 0) typical_median = values[n / 2];
                var path_buffer_class: [4200]u8 = undefined;
                if (frontierPath(&path_buffer_class, s, class)) |candidate| input = gpa.dupe(u8, candidate) catch null;
            }
            points.append(gpa, .{ .input_length = l, .cost = c, .typical_median = typical_median, .input = input }) catch {};
        };
        entries.append(gpa, .{
            .metric = metricFlag(s.metric),
            .per_byte = s.per_byte,
            .per_byte_floor = budget.per_byte_floor,
            .budget_limit = ceiling(s),
            .worst = st.best,
            .input = gpa.dupe(u8, path) catch "",
            .input_length = len,
            .cost_per_byte = per_byte,
            .median = median,
            .worst_over_median = ratio,
            .found_at_seconds = @as(f64, @floatFromInt(st.best_ms)) / 1000.0,
            .improvements = st.history.items.len,
            .kept_for_cost = st.kept,
            .worst_case_exponent = worst_fit,
            .typical_exponent = typical,
            .growth_claim = claim,
            .growth_claim_holds = holds,
            .worst_by_size = points.items,
        }) catch {};
    }
    if (spec_count != 0) {
        var name_buffer: [64]u8 = undefined;
        progress("  next: TARGET show {s}/{s}; TARGET cost {s}/; TARGET minimize {s}/{s} OUT --keep-cost={s}:90\n", .{ worst_dir, specName(&name_buffer, specs[0]), worst_dir, worst_dir, specName(&name_buffer, specs[0]), specName(&name_buffer, specs[0]) });
    }
    const record: SummaryJson = .{ .target = target_name, .inputs = execs, .seconds = elapsed, .feedback = feedback, .confirmations = confirmations, .sampled_inputs = reservoir_len, .entries = entries.items };
    const bytes = std.json.Stringify.valueAlloc(gpa, record, .{}) catch return;
    var path_buffer: [4200]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}/summary.json", .{worst_dir}) catch return;
    writeAtomic(path, bytes);
    if (claim_failed) {
        // A campaign-level finding: the supervisor classifies this line, and
        // the nonzero exit makes the exploration a finding.
        writeFd(2, claim_message);
        if (progress_fd != 2) writeFd(progress_fd, claim_message);
        std.c._exit(1);
    }
}

// ---------------------------------------------------------------------------
// `TARGET cost PATH... [--runs=N]`

/// Measure saved inputs in this process: instructions and time are the
/// minimum of N runs (default 7), every other metric is exact. Prints one
/// row per input, budget verdicts when budgets are set, and a scaling fit.
pub fn costCommand(argc: c_int, argv: [*][*:0]u8) void {
    if (argc < 2 or !std.mem.eql(u8, std.mem.span(argv[1]), "cost")) return;
    const gpa = std.heap.c_allocator;
    var runs: u32 = 7;
    var paths: std.ArrayList([]const u8) = .empty;
    var i: usize = 2;
    while (i < @as(usize, @intCast(argc))) : (i += 1) {
        const arg = std.mem.span(argv[i]);
        if (std.mem.startsWith(u8, arg, "--runs=")) {
            runs = std.fmt.parseUnsigned(u32, arg[7..], 10) catch fatal("invalid {s}", .{arg});
            if (runs == 0) runs = 1;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            fatal("unknown cost option: {s}", .{arg});
        } else paths.append(gpa, arg) catch fatal("out of memory", .{});
    }
    if (paths.items.len == 0) paths.append(gpa, ".roc-star/worst") catch fatal("out of memory", .{});
    calibrate();
    want_instructions = counters.available;
    enabled = true;
    const Row = CostRow;
    var rows: std.ArrayList(Row) = .empty;
    for (paths.items) |path| {
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(gpa);
        if (std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true })) |dir_const| {
            var dir = dir_const;
            defer dir.close(io());
            var it = dir.iterate();
            while (it.next(io()) catch |err| fatal("cannot list {s}: {s}", .{ path, @errorName(err) })) |entry| {
                if (entry.kind != .file or std.mem.endsWith(u8, entry.name, ".json") or std.mem.indexOf(u8, entry.name, ".tmp-") != null) continue;
                const name = std.fs.path.join(gpa, &.{ path, entry.name }) catch fatal("out of memory", .{});
                names.append(gpa, name) catch fatal("out of memory", .{});
            }
            if (names.items.len == 0) fatal("no inputs to measure in {s}", .{path});
            std.mem.sort([]const u8, names.items, {}, struct {
                fn less(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.less);
        } else |_| names.append(gpa, path) catch fatal("out of memory", .{});
        for (names.items) |name| {
            const bytes = readFile(gpa, name) catch |err| fatal("cannot read {s}: {s}", .{ name, @errorName(err) });
            defer gpa.free(bytes);
            const first = rerun(bytes);
            const costs = confirm(bytes, first.costs, runs);
            rows.append(gpa, .{ .name = name, .len = bytes.len, .accepted = first.status == 0, .costs = costs }) catch fatal("out of memory", .{});
        }
    }
    if (agent.enabled) costAgent(gpa, rows.items, runs, argc, argv);
    progress("{s:>12} {s:>8} {s:>14} {s:>10} {s:>8} {s:>12} {s:>12} {s:>12} {s:>8} {s:>12}  input\n", .{ "instructions", "per byte", "allocs", "alloc B", "peak B", "moved B", "stack B", "ns", "bytes", "verdict" });
    var sizes: std.ArrayList(f64) = .empty;
    var instr: std.ArrayList(f64) = .empty;
    var over: usize = 0;
    for (rows.items) |r| {
        var verdict: []const u8 = if (r.accepted) "kept" else "rejected";
        var verdict_buffer: [96]u8 = undefined;
        if (r.accepted) if (budget.check(r.costs, r.len)) |v| {
            over += 1;
            verdict = std.fmt.bufPrint(&verdict_buffer, "OVER {s}{s}", .{ metricFlag(v.budget.metric), if (v.budget.per_byte) "/byte" else "" }) catch "OVER";
        };
        const c = r.costs;
        var instruction_buffer: [64]u8 = undefined;
        const instructions = if (want_instructions)
            std.fmt.bufPrint(&instruction_buffer, "{d:>12} {d:>8.1}", .{ c.get(.instructions), @as(f64, @floatFromInt(c.get(.instructions))) / @as(f64, @floatFromInt(@max(r.len, budget.per_byte_floor))) }) catch ""
        else
            "         n/a      n/a";
        progress("{s} {d:>14} {d:>10} {d:>8} {d:>12} {d:>12} {d:>12} {d:>8} {s:>12}  {s}\n", .{
            instructions,
            c.get(.allocs),
            c.get(.alloc_bytes),
            c.get(.peak_live_bytes),
            c.get(.realloc_moved_bytes),
            c.get(.stack_bytes),
            c.get(.ns),
            r.len,
            verdict,
            r.name,
        });
        if (r.accepted and want_instructions) {
            sizes.append(gpa, @floatFromInt(r.len)) catch {};
            instr.append(gpa, @floatFromInt(c.get(.instructions))) catch {};
        }
    }
    if (fit(sizes.items, instr.items)) |f| progress("instructions grow as size^{d:.2} over these inputs (r2 {d:.2}, {d} inputs)\n", .{ f.exponent, f.r2, f.points });
    progress("{s}: minimum of {d} runs; other metrics exact; per byte uses a floor of {d} bytes\n", .{
        if (want_instructions) "instructions and ns" else "ns",
        runs,
        budget.per_byte_floor,
    });
    std.c._exit(if (over != 0) 1 else 0);
}

const CostRow = struct { name: []const u8, len: usize, accepted: bool, costs: Costs };

/// The agent report of `cost` (see agent.zig); exits like the command.
fn costAgent(gpa: std.mem.Allocator, rows: []const CostRow, runs: u32, argc: c_int, argv: [*][*:0]u8) noreturn {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    const arena = arena_state.allocator();
    var doc = agent.Doc.init(arena);
    var name_buffer: [256]u8 = undefined;
    const name = if (host) |h| h.target_name(&name_buffer) else "target";
    // The selected property goes into every command printed, so a command
    // also works on a suite.
    const target: []const []const u8 = if (host != null) &.{commands.targetOption(arena, name)} else &.{};
    const program = std.mem.concat(arena, []const u8, &.{ &.{std.mem.span(argv[0])}, target }) catch &.{};
    var over: std.ArrayList(struct { row: CostRow, text: []const u8 }) = .empty;
    var rejected: usize = 0;
    for (rows) |r| {
        if (!r.accepted) {
            rejected += 1;
            continue;
        }
        if (budget.check(r.costs, r.len)) |v| {
            var buffer: [512]u8 = undefined;
            const text = std.mem.trimEnd(u8, budget.describe(&buffer, v), "\n");
            const prefix = "[roc-star budget exceeded] ";
            over.append(arena, .{ .row = r, .text = arena.dupe(u8, if (std.mem.startsWith(u8, text, prefix)) text[prefix.len..] else text) catch "" }) catch {};
        }
    }
    doc.p("# roc-star cost: {s}\n", .{name});
    doc.p("verdict: {s} (exit {d}): {d} {s} measured, {d} over budget, {d} rejected\n", .{ if (over.items.len != 0) "over_budget" else "measured", @as(u8, if (over.items.len != 0) 1 else 0), rows.len, if (rows.len == 1) "input" else "inputs", over.items.len, rejected });
    doc.section("Findings");
    if (over.items.len == 0) doc.raw("none\n");
    var budget_flags: [1024]u8 = undefined;
    var flags: std.ArrayList([]const u8) = .empty;
    var each = std.mem.tokenizeScalar(u8, budget.commandLineFlags(&budget_flags), ' ');
    while (each.next()) |one| flags.append(arena, one) catch {};
    flags.append(arena, agent.flag) catch {};
    for (over.items[0..@min(10, over.items.len)], 1..) |o, i| {
        doc.p("### {d}. over budget: {s} ({d} bytes)\n- {s}\n", .{ i, o.row.name, o.row.len, o.text });
        doc.command("reproduce", commands.line(arena, std.mem.concat(arena, []const u8, &.{ program, &.{ "replay", o.row.name }, flags.items }) catch &.{}));
    }
    doc.section("Inputs");
    doc.raw("| input | bytes | instructions | allocs | requested | peak live | stack | time | verdict |\n|---|---:|---:|---:|---:|---:|---:|---:|---|\n");
    // The costliest by instructions first, at most 20.
    const order = arena.dupe(CostRow, rows) catch @constCast(rows);
    std.mem.sort(CostRow, order, {}, struct {
        fn more(_: void, a: CostRow, b: CostRow) bool {
            return a.costs.get(.instructions) > b.costs.get(.instructions);
        }
    }.more);
    for (order[0..@min(20, order.len)]) |r| {
        const c = r.costs;
        doc.p("| {s} | {d} | {s} | {d} | {s} | {s} | {s} | {s} | {s} |\n", .{
            r.name,                                                                                           r.len,
            agent.fmtCount(arena, @floatFromInt(c.get(.instructions))),                                       c.get(.allocs),
            agent.fmtBytes(arena, @floatFromInt(c.get(.alloc_bytes))),                                        agent.fmtBytes(arena, @floatFromInt(c.get(.peak_live_bytes))),
            if (c.get(.stack_bytes) == 0) "-" else agent.fmtBytes(arena, @floatFromInt(c.get(.stack_bytes))), agent.fmtDuration(arena, @floatFromInt(c.get(.ns))),
            if (!r.accepted) "rejected" else if (budget.check(r.costs, r.len) != null) "OVER" else "kept",
        });
    }
    if (order.len > 20) doc.p("({d} of {d} inputs shown, costliest first)\n", .{ 20, order.len });
    var sizes: std.ArrayList(f64) = .empty;
    var instr: std.ArrayList(f64) = .empty;
    for (rows) |r| if (r.accepted) {
        sizes.append(arena, @floatFromInt(r.len)) catch {};
        instr.append(arena, @floatFromInt(r.costs.get(.instructions))) catch {};
    };
    if (fit(sizes.items, instr.items)) |f| doc.p("growth: instructions grow as size^{d:.2} over these inputs (r2 {d:.2}, {d} inputs)\n", .{ f.exponent, f.r2, f.points });
    doc.section("Limits");
    doc.p("- instructions and time are the minimum of {d} runs; the other metrics are exact; stack is measured only in a --fuzz build\n", .{runs});
    if (!budget.active()) doc.raw("- no budget is set: pass --max-METRIC=N or declare one with Target.with_budget to judge inputs\n");
    doc.section("Next commands");
    var again: std.ArrayList([]const u8) = .empty;
    again.appendSlice(arena, program) catch {};
    for (1..@intCast(argc)) |i| {
        const arg = std.mem.span(argv[i]);
        const repeated = for (flags.items) |one| {
            if (std.mem.eql(u8, one, arg)) break true;
        } else false;
        if (!repeated) again.append(arena, arg) catch {};
    }
    again.appendSlice(arena, flags.items) catch {};
    doc.command("re-run", commands.line(arena, again.items));
    doc.raw("- no JSON report for cost: the table above is the result\n");
    doc.emit();
    std.c._exit(if (over.items.len != 0) 1 else 0);
}

test "size classes are quarter octaves" {
    try std.testing.expectEqual(@as(usize, 0), sizeClass(1));
    try std.testing.expectEqual(@as(usize, 4), sizeClass(2));
    try std.testing.expectEqual(@as(usize, 40), sizeClass(1024));
}

test "fit recovers a quadratic" {
    const sizes = [_]f64{ 10, 20, 40, 80, 160 };
    var values: [5]f64 = undefined;
    for (sizes, 0..) |s, i| values[i] = 3 * s * s;
    const f = fit(&sizes, &values).?;
    try std.testing.expectApproxEqAbs(@as(f64, 2), f.exponent, 1e-9);
}
