//! Runs a suite serially and owns the only write connection to its database.
const std = @import("std");
const native = @import("native.zig");
const job_child = @import("job_child.zig");
const db = @import("report_db.zig");
const ingest = @import("suite_ingest.zig");
const wire = @import("suite_wire.zig");
const profile = @import("perf/profile_command.zig");
const serve = @import("perf/serve.zig");
const builtin = @import("builtin");
const counters = @import("perf/counters.zig");
const environment = @import("suite_environment.zig");
const quality = @import("quality_runner.zig");
const advice = @import("suite_advice.zig");
const agent = @import("perf/agent.zig");
const growth_limit = @import("perf/growth_limit.zig");
const commands = @import("commands.zig");
const recorded_commands = @import("recorded_commands.zig");
const suite_compare = @import("suite_compare.zig");
const verdicts = @import("verdict.zig");
const reasons = @import("suite_reasons.zig");
const exit_cause = @import("exit_cause.zig");
const trace = @import("suite_trace.zig");

const Allocator = std.mem.Allocator;
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

/// A new directory for the files of one run, in the system's place for them.
/// Not below the working directory: a corpus adds more than 100 characters,
/// and Windows refuses a path of 260.
pub fn scratchDir(a: Allocator, comptime name: []const u8) !?[]const u8 {
    var buffer: [1024]u8 = undefined;
    const root: []const u8 = if (native.windows) blk: {
        const len = native.star_temp_dir(&buffer, buffer.len);
        if (len <= 0) return null;
        break :blk buffer[0..@intCast(len)];
    } else "/tmp";
    const template = try std.fmt.allocPrintSentinel(a, "{s}/" ++ name ++ "-XXXXXX", .{root}, 0);
    return std.mem.span(mkdtemp(template.ptr) orelse return null);
}
extern "c" fn sysconf(name: c_int) c_long;
const fileno = native.fileno;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub const Kind = enum {
    solve,
    model_explore,
    model_mutants,
    fuzz,
    fuzz_mutants,
    profile,
    bench_workload,
    bench_scenario,

    fn filterName(self: Kind) []const u8 {
        return switch (self) {
            .model_explore, .model_mutants => "model",
            .fuzz, .fuzz_mutants => "fuzz",
            .bench_workload, .bench_scenario => "bench",
            else => @tagName(self),
        };
    }

    /// A worker of this kind ends its stream with a verdict. A profile or
    /// bench worker sends none when it succeeds, and a mutants member grades
    /// many workers.
    fn sendsVerdict(self: Kind) bool {
        return self == .solve or self == .model_explore or self == .fuzz;
    }
};

pub const Host = struct {
    count: *const fn () u64,
    name: *const fn (Allocator, u64) []const u8,
    kind: *const fn (u64) Kind,
    /// Whether a `fuzz` member's input is a recording of a run. The suite
    /// checks its declared recordings and starts no campaign or profile.
    recorded: ?*const fn (u64) bool = null,
    instrumented: bool,
    mutant_count: ?*const fn (u64) u64 = null,
    mutant_name: ?*const fn (Allocator, u64, u64) []const u8 = null,
    mutant_seconds: ?*const fn (u64) u64 = null,
    paired_target: ?*const fn (Allocator, u64) []const u8 = null,
    /// The budgets that a property declares, as the options that set them.
    budgets: ?*const fn (Allocator, u64) []const []const u8 = null,
};

const Probe = struct { seq: i64, sizes: ?[]const u8 = null, witnesses: []const i64 = &.{} };

const Options = struct {
    probe: ?Probe = null,
    path: ?[:0]const u8 = null,
    name: ?[]const u8 = null,
    only: ?[]const u8 = null,
    seconds: [:0]const u8 = "60",
    fuzz_options: [24][]const u8 = undefined,
    fuzz_option_count: usize = 0,
    source_dirs: [16][]const u8 = undefined,
    source_count: usize = 0,
    sentinel: bool = false,
    shrink_findings: bool = false,
    certify: bool = false,
    timeout: ?u64 = null,
    serve_options: ?serve.Options = null,
    help: bool = false,

    /// The last `--memory-limit=MB`, which profiles and benchmarks take too.
    fn memoryLimit(options: *const Options) ?[]const u8 {
        var limit: ?[]const u8 = null;
        for (options.fuzz_options[0..options.fuzz_option_count]) |option| {
            if (std.mem.startsWith(u8, option, "--memory-limit=")) limit = option;
        }
        return limit;
    }
};

pub const Status = enum {
    verified,
    passed_bounded,
    improved,
    inconclusive,
    finding,
    @"error",
    /// Its worker had no recorded input to check. Nothing is known about it.
    nothing_to_check,

    pub fn exitCode(status: Status) u8 {
        return switch (status) {
            .verified, .passed_bounded, .improved => 0,
            .inconclusive, .finding => 1,
            .@"error" => 2,
            .nothing_to_check => nothing_exit,
        };
    }
};
const nothing_exit = @import("verdict.zig").nothing_exit;

const Member = struct { id: i64, host_index: u64 = 0, name: []const u8, kind: Kind, recorded: bool = false };
var interrupted = false;
/// The suite's recording. A probe and a report leave it off.
var recording: trace.Recorder = .{};

fn interrupt(_: std.c.SIG) callconv(.c) void {
    markInterrupted();
}

fn markInterrupted() callconv(.c) void {
    @atomicStore(bool, &interrupted, true, .release);
}

fn wasInterrupted() bool {
    return @atomicLoad(bool, &interrupted, .acquire);
}

fn installInterrupt() void {
    if (native.windows) return native.star_interrupt(&markInterrupted);
    var action: std.c.Sigaction = .{ .handler = .{ .handler = &interrupt }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&action.mask);
    _ = std.c.sigaction(.INT, &action, null);
    _ = std.c.sigaction(.TERM, &action, null);
    serve.onHangup(&action);
}

/// On Windows a process in this job ends when the handle is closed, which the
/// system does for a suite that is killed. The browser that a report server
/// opens is not part of the job.
const ServerJob = struct {
    const Limits = extern struct {
        process_time: i64 = 0,
        job_time: i64 = 0,
        flags: u32,
        minimum_working_set: usize = 0,
        maximum_working_set: usize = 0,
        active_processes: u32 = 0,
        affinity: usize = 0,
        priority: u32 = 0,
        scheduling: u32 = 0,
        io: [6]u64 = @splat(0),
        memory: [4]usize = @splat(0),
    };
    extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn SetInformationJobObject(*anyopaque, c_int, *const Limits, u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(*anyopaque, *anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn SetLastError(u32) callconv(.winapi) void;

    fn hold(process: *anyopaque) ?*anyopaque {
        if (!native.windows) return null;
        const job = CreateJobObjectW(null, null) orelse return null;
        // KILL_ON_JOB_CLOSE and SILENT_BREAKAWAY_OK.
        const limits: Limits = .{ .flags = 0x2000 | 0x1000 };
        const extended_limits = 9;
        if (SetInformationJobObject(job, extended_limits, &limits, @sizeOf(Limits)) != 0 and AssignProcessToJobObject(job, process) != 0) return job;
        const refusal = GetLastError();
        _ = native.CloseHandle(job);
        SetLastError(refusal);
        return null;
    }
};

fn elapsed(started: u64) u64 {
    return (profile.nowNs() - started) / std.time.ns_per_ms;
}

pub fn pageSize() ?u64 {
    if (native.windows) return std.heap.pageSize();
    const page = sysconf(if (builtin.os.tag == .macos) 29 else 30);
    return if (page > 0) @intCast(page) else null;
}

fn optionValue(arg: [:0]const u8, prefix: []const u8) ?[:0]const u8 {
    return if (std.mem.startsWith(u8, arg, prefix)) arg[prefix.len..] else null;
}

fn parse(argc: usize, argv: [*][*:0]u8) !Options {
    var result: Options = .{};
    var want_serve = false;
    var server: serve.Options = .{};
    for (2..argc) |i| {
        const arg = std.mem.span(argv[i]);
        if (optionValue(arg, "--db=")) |value| {
            if (value.len == 0) return error.EmptyDatabasePath;
            result.path = value;
        } else if (optionValue(arg, "--target=")) |value| {
            if (value.len == 0 or result.name != null) return error.InvalidTarget;
            result.name = value;
        } else if (optionValue(arg, "--only=")) |value| {
            var filters = std.mem.splitScalar(u8, value, ',');
            while (filters.next()) |filter| {
                for (std.enums.values(Kind)) |kind| {
                    if (std.mem.eql(u8, filter, kind.filterName())) break;
                } else return error.InvalidDiscipline;
            }
            result.only = value;
        } else if (optionValue(arg, "--time=")) |value| {
            if (try std.fmt.parseInt(u32, value, 10) == 0) return error.UnboundedSuite;
            result.seconds = value;
        } else if (optionValue(arg, "--timeout=")) |value| {
            const seconds = try std.fmt.parseInt(u32, value, 10);
            if (seconds == 0) return error.UnboundedSuite;
            result.timeout = @as(u64, seconds) * 1000;
        } else if (optionValue(arg, "--source-dir=")) |value| {
            if (value.len == 0 or result.source_count == result.source_dirs.len) return error.InvalidSourceDirectory;
            result.source_dirs[result.source_count] = arg;
            result.source_count += 1;
        } else if (optionValue(arg, "--port=")) |value| {
            server.port = try std.fmt.parseInt(u16, value, 10);
        } else if (std.mem.eql(u8, arg, "--no-open")) {
            server.open_browser = false;
        } else if (std.mem.eql(u8, arg, "--shrink-findings")) {
            result.shrink_findings = true;
        } else if (std.mem.eql(u8, arg, "--sentinel")) {
            result.sentinel = true;
        } else if (std.mem.eql(u8, arg, "--certify")) {
            result.certify = true;
        } else if (std.mem.eql(u8, arg, "--serve")) {
            want_serve = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            result.help = true;
        } else if (isFuzzOption(arg)) {
            if (result.fuzz_option_count >= result.fuzz_options.len) return error.TooManyFuzzOptions;
            result.fuzz_options[result.fuzz_option_count] = arg;
            result.fuzz_option_count += 1;
        } else return error.UnknownSuiteOption;
    }
    if (want_serve) result.serve_options = server else if (server.port != null or !server.open_browser) return error.ExpectedServe;
    return result;
}

fn isFuzzOption(arg: []const u8) bool {
    for ([_][]const u8{ "--maximize=", "--max-growth=", "--max-", "--per-byte-floor=", "--cost-feedback=", "--runs=", "--seed=", "--memory-limit=" }) |prefix| {
        if (std.mem.startsWith(u8, arg, prefix)) return true;
    }
    return std.mem.eql(u8, arg, "--per-byte") or std.mem.eql(u8, arg, "--allow-unreached-goals");
}

/// Whether `check` enforces this option on each example.
fn limitsOneInput(option: []const u8) bool {
    if (std.mem.startsWith(u8, option, "--max-growth=") or std.mem.startsWith(u8, option, "--max-input-size=")) return false;
    return std.mem.startsWith(u8, option, "--max-") or std.mem.startsWith(u8, option, "--per-byte-floor=") or std.mem.startsWith(u8, option, "--memory-limit=");
}

pub fn run(argc: usize, argv: [*][*:0]u8, host: Host) noreturn {
    const exe = if (argc > 0) std.mem.span(argv[0]) else "TARGET";
    const options = parse(argc, argv) catch |err| failCmd("suite", exe, err);
    if (options.help) {
        profile.print(
            \\TARGET suite [--db=PATH] [--only=solve,model,fuzz,profile,bench] [--target=NAME]
            \\             [--time=SECONDS] [--timeout=SECONDS] [--certify] [--serve [--port=N] [--no-open]] [--agent]
            \\
            \\Run targets in series and save evidence to a new SQLite database.
            \\--time sets the fuzz campaign duration (default 60 seconds).
            \\--timeout sets the total deadline per target.
            \\--memory-limit=MB sets the memory that a process running a fuzz, profile or bench target may hold;
            \\0 is no limit. It has no effect on solve and model targets.
            \\--certify requests LRAT proof certification for Solve and symbolic Model claims (also ROC_STAR_SOLVE_CERTIFY=1).
            \\--source-dir=DIR adds a source lookup root for profiles and benchmarks.
            \\--sentinel reports how much the speed of the machine changed during each benchmark.
            \\--shrink-findings requests a short minimization of captured fuzz failures.
            \\--agent prints one compact Markdown repair report on stdout (also ROC_STAR_AGENT=1).
            \\
        , .{});
        std.c._exit(0);
    }
    for (options.fuzz_options[0..options.fuzz_option_count]) |option| {
        if (quality.optionProblem(std.heap.c_allocator, option) catch |err| failCmd("suite", exe, err)) |why| {
            writeAllFd(2, std.fmt.allocPrint(std.heap.c_allocator, "roc-star suite: {s}\n", .{why}) catch "");
            std.c._exit(2);
        }
    }
    const exit = runSuite(argc, argv, host, options) catch |err| failCmd("suite", exe, err);
    std.c._exit(exit);
}

fn writeAllFd(fd: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = native.write(fd, left.ptr, left.len);
        if (n <= 0) return;
        left = left[@intCast(n)..];
    }
}

fn failCmd(cmd: []const u8, exe: []const u8, err: anyerror) noreturn {
    const name = @errorName(err);
    const known = advice.find(cmd, err);
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const command = if (known) |one| if (one.arguments.len > 0) commands.line(a, std.mem.concat(a, []const u8, &.{ &.{exe}, one.arguments }) catch &.{exe}) else null else null;
    if (agent.enabled) {
        var doc = agent.Doc.init(a);
        doc.p("# roc-star {s}: error\n", .{cmd});
        doc.p("verdict: error (exit 2): {s}\n", .{name});
        doc.p("trust: degraded ({s})\n", .{name});
        doc.raw("repair_classes: artifact_or_environment_drift\n");
        doc.section("Findings");
        doc.p("### 1. [artifact_or_environment_drift] {s}: {s}\n", .{ cmd, name });
        doc.p("- diagnosis: command failed before producing a complete report (`{s}`)\n", .{name});
        if (known) |one| doc.p("- advice: {s}\n", .{one.text});
        doc.section("Next commands");
        if (command) |line| doc.command(known.?.label, line);
        doc.command("inspect CLI usage", commands.line(a, &.{ exe, cmd, "--help" }));
        doc.emit();
        std.c._exit(2);
    }
    const prefix = if (std.mem.eql(u8, cmd, "report")) "roc-star report: " else if (std.mem.eql(u8, cmd, "serve")) "roc-star serve: " else "roc-star suite: ";
    writeAllFd(2, prefix);
    writeAllFd(2, name);
    if (known) |one| {
        writeAllFd(2, ": ");
        writeAllFd(2, one.text);
    }
    writeAllFd(2, "\n");
    if (command) |line| {
        writeAllFd(2, "  ");
        writeAllFd(2, known.?.label);
        writeAllFd(2, ": ");
        writeAllFd(2, line);
        writeAllFd(2, "\n");
    }
    std.c._exit(2);
}

fn runSuite(argc: usize, argv: [*][*:0]u8, host: Host, options: Options) !u8 {
    const gpa = std.heap.c_allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = profile.io();
    const started = profile.nowNs();
    const epoch = std.Io.Timestamp.now(io, .real).toSeconds();
    const path = options.path orelse try std.fmt.allocPrintSentinel(a, "roc-star-{d}-{d}.sqlite", .{ epoch, native.getpid() }, 0);
    const exe = std.process.executablePathAlloc(io, a) catch std.mem.span(argv[0]);
    if (host.count() == 0 or host.count() > 4096) return error.InvalidTargetInventory;
    var members: std.ArrayList(Member) = .empty;
    const names = try a.alloc([]const u8, @intCast(host.count()));
    const kinds = try a.alloc(Kind, names.len);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (names, kinds, 0..) |*name, *kind, i| {
        name.* = host.name(a, @intCast(i));
        kind.* = host.kind(@intCast(i));
        if (name.len == 0 or name.len > 1024) return error.InvalidTargetName;
        const entry = try seen.getOrPut(a, name.*);
        if (entry.found_existing) return error.DuplicateTargetName;
    }
    for (std.enums.values(Kind)) |kind| {
        if (options.only) |filter| {
            var words = std.mem.splitScalar(u8, filter, ',');
            while (words.next()) |word| {
                if (std.mem.eql(u8, word, kind.filterName())) break;
            } else continue;
        }
        for (names, kinds, 0..) |name, actual, host_index| {
            if (actual != (if (kind == .profile) Kind.fuzz else kind)) continue;
            if (options.name) |wanted| if (!std.mem.eql(u8, wanted, name)) continue;
            const recorded = actual == .fuzz and if (host.recorded) |ask| ask(@intCast(host_index)) else false;
            // A profile measures the inputs a campaign kept.
            if (recorded and kind == .profile) continue;
            try members.append(a, .{ .id = @intCast(members.items.len + 1), .host_index = @intCast(host_index), .kind = kind, .name = name, .recorded = recorded });
        }
    }
    if (members.items.len == 0) return error.NoMatchingTargets;
    const scratch = try scratchDir(a, "roc-star-suite") orelse return error.CannotCreateSuiteScratch;
    defer std.Io.Dir.cwd().deleteTree(io, scratch) catch {};

    var database = try db.Database.create(path);
    // Given up after the database is closed.
    var writer_lock = db.WriterLock.take(path);
    defer if (writer_lock) |lock| lock.release();
    var db_open = true;
    defer if (db_open) database.close();
    // A suite that stops on an error does not leave a recording that says it
    // is still running.
    errdefer if (db_open) {
        database.run("UPDATE run_meta SET status='error',finished_at_utc=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=1", .{}) catch {};
        finishDatabase(database) catch {};
    };
    var command: std.ArrayList(u8) = .empty;
    for (0..argc) |i| {
        if (i != 0) try command.append(a, ' ');
        try command.appendSlice(a, std.mem.span(argv[i]));
    }
    profile.calibrateCounters();
    const linux_counter = builtin.os.tag == .linux and counters.available;
    const mac_counter = builtin.os.tag == .macos and counters.available;
    try database.run(
        \\UPDATE run_meta SET started_at_utc=strftime('%Y-%m-%dT%H:%M:%fZ','now'), status='running',
        \\command=?1, executable=?2, os=?3, arch=?4, abi=?5, instrumented=?6, page_size=?7,
        \\headline_metric=?8, counter_backend=?9, counter_scope=?10, counter_verified=?11,
        \\counter_overhead_insns=?12, clock_source=?13, clock_tick_ns=?14, realloc_always_copies=1,
        \\lowering_policy=?15,writer_lock=?16
        \\WHERE id=1
    , .{
        command.items,                                   exe,                                                        @tagName(builtin.os.tag),                                                                                                                    @tagName(builtin.cpu.arch),                                                               @tagName(builtin.abi),
        @as(i64, @intFromBool(host.instrumented)),       if (pageSize()) |page| @as(?i64, @intCast(page)) else null, if (counters.available) "instructions" else "ns",                                                                                            if (linux_counter) "perf_event_open" else if (mac_counter) "proc_pid_rusage" else "none", if (linux_counter) "thread_user_only" else if (mac_counter) "process_user_kernel" else "none",
        @as(i64, @intFromBool(counters.available)),      @as(i64, @intCast(counters.overhead.instructions)),         if (native.windows) "QueryPerformanceCounter" else if (builtin.os.tag == .macos) "mach_absolute_time" else "clock_gettime(CLOCK_MONOTONIC)", profile.clockTickNs(),                                                                    if (std.c.getenv("ROC_STAR_POLICY")) |policy| std.mem.span(policy) else "lss-speed",
        if (writer_lock != null) @as(?i64, 1) else null,
    });
    try environment.save(a, io, database);
    const declared = try a.alloc([2][]const u8, names.len);
    for (declared, names, kinds) |*pair, name, kind| pair.* = .{ name, @tagName(kind) };
    try database.run("UPDATE run_meta SET declared_targets_json=?1 WHERE id=1", .{try std.json.Stringify.valueAlloc(a, declared, .{})});
    if (!counters.available) {
        try database.run("INSERT INTO notes(severity,code,message) VALUES ('caveat','no_pmu','Hardware counters were unavailable. The growth of a benchmark is that of the CPU time of the measured thread. Other times are wall times, which include waits.')", .{});
    } else if (mac_counter) {
        try database.run("INSERT INTO notes(severity,code,message) VALUES ('caveat','macos_pmu_kernel_scope','The retired-instruction count covers the whole process, including kernel page faults.')", .{});
    }
    try database.exec("BEGIN");
    for (members.items) |member| {
        const budgets = if (member.kind != .fuzz) null else if (host.budgets) |read| try std.json.Stringify.valueAlloc(a, read(a, member.host_index), .{}) else null;
        try database.run("INSERT INTO targets(target_id,seq_order,name,kind,status,budgets_json) VALUES (?1,?1,?2,?3,'pending',?4)", .{ member.id, member.name, @tagName(member.kind), budgets });
    }
    try database.exec("COMMIT");

    recording.start(database, trace.Detail.fromEnvironment(), .{
        .app = std.fs.path.basename(exe),
        .app_build = try recordedText(a, database, "SELECT binary_sha256 FROM run_meta WHERE id=1"),
        .platform_release = try recordedText(a, database, "SELECT platform_release FROM run_meta WHERE id=1"),
    });
    // A suite that stops on an error still ends its recording.
    // The supervisor exits with status 2 on an error of its own.
    errdefer recording.finish(.{ .ending = "error", .exit_code = 2, .reason = "host_error" });
    recording.suite = recording.begin(.host, "suite", null, .{ .members = members.items.len, .timeout_ms = options.timeout, .fuzz_seconds = std.fmt.parseInt(u32, options.seconds, 10) catch null, .instrumented = host.instrumented });

    installInterrupt();
    try quality.supervision.beginSupervising();
    var server: ?std.process.Child = null;
    defer if (server) |*child| child.kill(io);
    var server_job: ?*anyopaque = null;
    defer if (native.windows) if (server_job) |job| {
        _ = native.CloseHandle(job);
    };
    if (options.serve_options) |server_options| {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ exe, "__suite_live", path });
        if (server_options.port) |port| try args.append(a, try std.fmt.allocPrint(a, "--port={d}", .{port}));
        if (!server_options.open_browser) try args.append(a, "--no-open");
        const held = try job_child.spawn(io, .{ .argv = args.items, .stdin = .ignore, .pgid = if (native.windows) null else 0 }, &ServerJob.hold);
        server = held.child;
        server_job = held.job;
    }

    if (options.certify) {
        if (setenv("ROC_STAR_SOLVE_CERTIFY", "1", 1) != 0) return error.CannotEnableCertify;
        syncZigGlobalEnviron();
    }

    var exit: u8 = 0;
    for (members.items) |member| {
        if (wasInterrupted()) break;
        if (!agent.enabled) profile.print("suite [{d}/{d}] {s} {s}\n", .{ member.id, members.items.len, member.kind.filterName(), member.name });
        const status = superviseMember(a, exe, scratch, member, &database, options, started, host) catch |err| {
            recording.finish(.{ .ending = "error", .exit_code = 2, .reason = "host_error", .@"error" = @errorName(err) });
            return err;
        };
        exit = @max(exit, status.exitCode());
    }
    if (wasInterrupted()) exit = 130;
    const run_status = if (exit == 0) "completed" else if (exit == 130) "interrupted" else if (exit == 2) "error" else "findings";
    try database.run("UPDATE run_meta SET status=?1,finished_at_utc=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=1", .{run_status});
    if (recording.suite) |suite| recording.end(.host, "suite", suite, .{ .status = run_status, .exit_code = exit });
    // `reason` is the run's status: completed, findings, error or interrupted.
    recording.finish(.{ .ending = if (exit == 130) "interrupted" else "exit", .exit_code = exit, .reason = run_status });
    try finishDatabase(database);
    database.close();
    db_open = false;
    if (agent.enabled) {
        var ro = try db.Database.openReadOnly(path);
        defer ro.close();
        const report_doc = try renderSuiteReport(a, ro, path, exe, .{ .command = "suite", .format = .md, .target = options.name });
        writeAllFd(1, report_doc);
    } else {
        var ro = try db.Database.openReadOnly(path);
        defer ro.close();
        const footer = try renderInteractiveFooter(a, ro);
        if (footer.len > 0) writeAllFd(1, footer);
        profile.print("Suite report: {s}\n", .{path});
        if (exit != 0 and exit != 130) writeAllFd(2, try renderNext(a, ro, path, exe));
    }
    // From here on the report server may add measurements.
    if (writer_lock) |lock| lock.release();
    writer_lock = null;
    if (server) |*child| {
        while (!wasInterrupted()) {
            if (native.windows) {
                switch (native.WaitForSingleObject(child.id.?, 100)) {
                    0 => {
                        if (!(try child.wait(io)).success() and exit == 0) exit = 2;
                        break;
                    },
                    258 => continue,
                    else => return error.CannotWaitForReportServer,
                }
            }
            var status: c_int = 0;
            const waited = std.c.waitpid(child.id.?, &status, std.c.W.NOHANG);
            if (waited > 0) {
                child.id = null;
                if (exit == 0 and status != 0) exit = 2;
                break;
            }
            if (waited < 0 and std.posix.errno(waited) != .INTR) return error.CannotWaitForReportServer;
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 100 * std.time.ns_per_ms }, null);
        }
    }
    return exit;
}

fn finishDatabase(database: db.Database) !void {
    const started = profile.nowNs();
    while (true) {
        database.finish() catch |err| {
            if (err != error.DatabaseBusy or elapsed(started) >= 5000) return err;
            if (native.windows) native.Sleep(20) else _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 20 * std.time.ns_per_ms }, null);
            continue;
        };
        return;
    }
}

/// Which step of a member's grading chose its status, in the order
/// `runMember` asks them.
const Reason = enum { record_error, deadline, interrupted, model_crash, signaled, truncated_frame, no_exit_status, verdict_exit_mismatch, verdict, no_verdict, exit_code, mutants, host_error };

/// The exit status a worker gives with a verdict that passes, or that reports
/// missing evidence or a finding. Any other verdict is an error whatever the
/// exit status.
fn verdictExit(verdict: u8) ?u8 {
    return switch (verdict) {
        0, 4, 5 => 0,
        1, 2 => 1,
        6 => nothing_exit,
        else => null,
    };
}

/// What ended a member from outside, before it was judged. Such an end says
/// nothing about the user's program. `targets.stopped_by` keeps it.
pub const StopCause = enum { interrupted, deadline, signal, host };

const Result = struct {
    status: Status,
    summary: ?[]const u8 = null,
    reason: Reason = .mutants,
    failure: ?[]const u8 = null,
    stopped_by: ?StopCause = null,

    fn cause(self: Result) ?StopCause {
        return self.stopped_by orelse switch (self.reason) {
            .interrupted => .interrupted,
            .deadline => .deadline,
            .record_error, .host_error => .host,
            else => null,
        };
    }
};

const interrupted_text = "Interrupted during execution";
const windows_interrupt = 0xC000013A; // STATUS_CONTROL_C_EXIT

/// Whether Ctrl-C ended a worker whose raw exit status is `bits`. On Windows
/// the console sends it to the workers too, and they may end before the suite
/// has heard of it, or say that they failed. Elsewhere they do not get it.
fn endedByInterrupt(windows: bool, bits: u32, asked: bool) bool {
    return windows and (bits == windows_interrupt or (asked and bits != 0));
}

/// Why a mutant member was not judged: some of its mutants were not tried.
fn mutantStop(rows: []const MutantRow, errored: u64) ?StopCause {
    if (errored > 0 and wasInterrupted()) return .interrupted;
    return if (cutOff(rows) > 0) .deadline else null;
}

/// `errored` counts the mutants without an outcome, tried or not.
fn missing(a: Allocator, rows: []const MutantRow, errored: u64) ![]const u8 {
    const skipped = cutOff(rows);
    if (skipped == 0) return std.fmt.allocPrint(a, "{d} errored", .{errored});
    if (skipped == errored) return std.fmt.allocPrint(a, "{d} not run", .{skipped});
    return std.fmt.allocPrint(a, "{d} errored, {d} not run", .{ errored - skipped, skipped });
}

/// Those that the end of the suite left out.
fn cutOff(rows: []const MutantRow) u64 {
    var count: u64 = 0;
    for (rows) |row| count += @intFromBool(std.mem.eql(u8, row.phase orelse "", "skipped") and std.mem.eql(u8, row.outcome, "Error"));
    return count;
}

/// Those that nothing ran, for whatever reason. A score needs all of them.
fn untried(rows: []const MutantRow) u64 {
    var count: u64 = 0;
    for (rows) |row| count += @intFromBool(std.mem.eql(u8, row.phase orelse "", "skipped"));
    return count;
}

/// The cause that a failed baseline worker gives its member.
fn baselineStop(stats: StreamStats) ?StopCause {
    if (stats.record_error != null) return .host;
    if (stats.timed_out) return .deadline;
    return if (stats.stopped != null) .interrupted else null;
}

fn recordedText(a: Allocator, database: db.Database, sql: [:0]const u8) !?[]const u8 {
    const stmt = try database.prepare(sql);
    defer stmt.finalize();
    if (try stmt.step() != .row) return null;
    const value = stmt.column(0);
    return if (value == .text) try a.dupe(u8, value.text) else null;
}

/// Why a recorded target failed, in the words of its recording; null when it
/// passed. A recording of an earlier release gets the words of this one.
pub fn failureReason(a: Allocator, database: db.Database, target_id: i64) !?[]const u8 {
    if (try recorded_commands.hasColumn(database, "targets", "failure_reason")) {
        const known = try database.prepare("SELECT failure_reason FROM targets WHERE target_id=?1");
        defer known.finalize();
        try known.bindInt(1, target_id);
        if (try known.step() == .row and known.column(0) == .text) return try a.dupe(u8, known.column(0).text);
    }
    return reasons.target(a, database, target_id);
}

/// What a target that passes leaves open: where a model can stop for good
/// although no rule says whether it may, the actions no run was found to take,
/// or the events that no input of a walk can choose.
fn notJudged(a: Allocator, database: db.Database, target_id: i64) !?[]const u8 {
    const stmt = try database.prepare("SELECT message FROM notes WHERE target_id=?1 AND code IN ('resting_state','action_not_reached','walk_events_beyond_byte') LIMIT 1");
    defer stmt.finalize();
    try stmt.bindInt(1, target_id);
    return if (try stmt.step() == .row and stmt.column(0) == .text) try a.dupe(u8, stmt.column(0).text) else null;
}

/// Why the target's growth limit was not judged. The agent report has it among
/// the notes of the target.
fn limitNotJudged(a: Allocator, database: db.Database, target_id: i64) !?[]const u8 {
    const stmt = try database.prepare("SELECT message FROM notes WHERE target_id=?1 AND code='max_growth_not_judged' LIMIT 1");
    defer stmt.finalize();
    try stmt.bindInt(1, target_id);
    return if (try stmt.step() == .row) try colStr(a, stmt, 0) else null;
}

/// How the declared growth limits ended, one for each benchmark, in one line.
/// Null without one, and for a recording older than what the line says.
fn growthLimits(a: Allocator, database: db.Database) !?[]const u8 {
    if (!try recorded_commands.hasColumn(database, "bench_growth_fits", "growth_ruled_out")) return null;
    const stmt = try database.prepare(
        \\SELECT min(max_growth_judged),max(max_growth_over),
        \\       CASE WHEN count(*) FILTER (WHERE max_growth_judged=0 AND growth_ruled_out IS NULL)=0 THEN max(growth_ruled_out) END
        \\FROM bench_growth_fits WHERE max_growth_declared IS NOT NULL GROUP BY target_id
    );
    defer stmt.finalize();
    var tally: growth_limit.Tally = .{};
    while (try stmt.step() == .row) tally.add(stmt.column(0).integer != 0, stmt.column(1).integer != 0, colReal(stmt, 2));
    return if (tally.declared == 0) null else try tally.words(a);
}

/// Run one member and commit its grade. The `member` record opens when the
/// target is marked running and closes in the transaction that stores its
/// status, so a reader never sees a grade without the reason for it.
fn superviseMember(a: Allocator, exe: []const u8, scratch: []const u8, member: Member, database: *db.Database, options: Options, started: u64, host: Host) !Status {
    const target_start = profile.nowNs();
    try database.run("UPDATE targets SET status='running',started_ms=?1 WHERE target_id=?2", .{ elapsed(started), member.id });
    recording.target = member.id;
    defer recording.target = null;
    const span = recording.begin(.host, "member", recording.suite, .{ .name = member.name, .kind = @tagName(member.kind), .input = if (member.recorded) @as(?[]const u8, "recording") else null });
    recording.member = span;
    defer recording.member = null;
    const result = runMember(a, exe, scratch, member, database, options, target_start, host) catch |err|
        Result{ .status = .@"error", .summary = @errorName(err), .reason = .host_error, .failure = @errorName(err) };
    try database.exec("BEGIN");
    errdefer database.exec("ROLLBACK") catch {};
    try database.run(
        "UPDATE targets SET status=?1,duration_ms=?2,summary_line=coalesce(?3,summary_line,?1),trust_level=coalesce(trust_level,?4),stopped_by=?6 WHERE target_id=?5",
        .{ @tagName(result.status), elapsed(target_start), result.summary, if (result.status == .@"error") "degraded" else if (result.status == .passed_bounded) "caveat" else if (result.status == .nothing_to_check) null else @as(?[]const u8, "full"), member.id, if (result.cause()) |cause| @as(?[]const u8, @tagName(cause)) else null },
    );
    if (try reasons.target(a, database.*, member.id)) |why| try database.run("UPDATE targets SET failure_reason=?1 WHERE target_id=?2", .{ why, member.id });
    recording.end(.host, "member", span, .{ .status = @tagName(result.status), .reason = @tagName(result.reason), .@"error" = result.failure });
    try database.exec("COMMIT");
    return result.status;
}

fn exited(bits: u32) bool {
    return if (native.windows) bits <= 255 else std.c.W.IFEXITED(bits);
}

fn signaled(bits: u32) bool {
    return if (native.windows) !exited(bits) else std.c.W.IFSIGNALED(bits);
}

fn exitStatus(bits: u32) u8 {
    return if (native.windows) @intCast(bits) else std.c.W.EXITSTATUS(bits);
}

const StreamStats = struct {
    status_bits: c_int = 0,
    stopped: ?[]const u8 = null,
    timed_out: bool = false,
    truncated_frame: bool = false,
    diagnostic: ?[]const u8 = null,
    /// `diagnostic` names a failure of the target's own.
    named: bool = false,
    duration_ms: u64 = 0,
    record_error: ?[]const u8 = null,
    /// Whether the supervisor saw the worker end, so `status_bits` is its status.
    reaped: bool = false,
    frames: u64 = 0,

    /// What ended the worker. Every kind of member and mutant asks this before
    /// it takes the end for a failure.
    fn cause(self: StreamStats) exit_cause.Cause {
        return exit_cause.cause(exit_cause.Status.of(@bitCast(self.status_bits)), self.named);
    }

    /// Why the supervisor stopped the worker, as a value; `stopped` is the sentence.
    fn stopReason(self: StreamStats) ?[]const u8 {
        if (self.record_error != null) return "record_error";
        if (self.timed_out) return "deadline";
        return if (self.stopped != null) "interrupt" else null;
    }
};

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

/// Run a worker to its end and record it: the `worker` record opens before
/// the process is started and closes after it has been reaped or killed.
fn spawnStreamWorker(
    a: Allocator,
    io: std.Io,
    argv: []const []const u8,
    log_path: [:0]const u8,
    started: u64,
    deadline_ms: ?u64,
    pgid_isolated: bool,
    ctx: anytype,
    comptime on_frame: fn (@TypeOf(ctx), wire.Tag, []const u8) anyerror!void,
) !StreamStats {
    // Only the member's own worker reports the app's events to the suite. A
    // mutant's worker runs a changed app.
    const member_worker = @TypeOf(ctx) == *IngestSink;
    const worker = recording.begin(.host, "worker", recording.member, .{ .role = if (member_worker) "member" else "mutant", .deadline_ms = deadline_ms });
    const stats = streamWorker(a, io, argv, log_path, started, deadline_ms, pgid_isolated, ctx, on_frame, worker, member_worker) catch |err| {
        recording.end(.host, "worker", worker, .{ .@"error" = @errorName(err) });
        return err;
    };
    const ended = trace.Exit.of(@bitCast(stats.status_bits));
    recording.end(.host, "worker", worker, .{
        .stop = stats.stopReason(),
        // A worker the supervisor stopped on Windows is killed without being reaped.
        .reaped = stats.reaped,
        .exited = if (stats.reaped) @as(?bool, ended.exited) else null,
        .exit_code = if (stats.reaped) ended.exit_code else null,
        .truncated = stats.truncated_frame,
        .frames = stats.frames,
    });
    return stats;
}

fn streamWorker(
    a: Allocator,
    io: std.Io,
    argv: []const []const u8,
    log_path: [:0]const u8,
    started: u64,
    deadline_ms: ?u64,
    pgid_isolated: bool,
    ctx: anytype,
    comptime on_frame: fn (@TypeOf(ctx), wire.Tag, []const u8) anyerror!void,
    worker: i64,
    relay_app_events: bool,
) !StreamStats {
    const start_ns = profile.nowNs();
    const log_file = native.fopen(log_path.ptr, "w+b") orelse return error.CannotCreateSuiteWorkerLog;
    defer _ = std.c.fclose(log_file);
    const log_fd = fileno(log_file);
    const log_output = native.file(log_fd);
    const held = try job_child.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .{ .file = log_output },
        .pgid = if (!native.windows and pgid_isolated) 0 else null,
    }, &job_child.whole);
    var child = held.child;
    const group = if (native.windows) held.job.? else if (pgid_isolated) -child.id.? else child.id.?;
    defer {
        if (native.windows) {
            _ = native.CloseHandle(group);
        } else _ = std.c.kill(group, .KILL);
        if (child.stdout) |file| {
            file.close(io);
            child.stdout = null;
        }
        child.kill(io);
    }
    var pending: std.ArrayList(u8) = .empty;
    const gpa = std.heap.c_allocator;
    defer pending.deinit(gpa);
    const pipe = child.stdout.?;
    if (native.windows) child.stdout = null;
    defer if (native.windows) pipe.close(io);
    const stream = pipe.handle;
    var pipe_open = true;
    var status_bits: c_int = 0;
    var stopped: ?[]const u8 = null;
    var timed_out = false;
    var record_error: ?[]const u8 = null;
    var chunk: [64 * 1024]u8 = undefined;
    var reaped = false;
    var frames: u64 = 0;
    var unread: ?u32 = null;
    if (recording.frames()) _ = recording.point(.host, "worker.spawned", worker, .{ .pid = if (native.windows) native.GetProcessId(child.id.?) else @as(i64, child.id.?) });

    while (pipe_open or child.id != null) {
        if (child.id) |pid| {
            if (native.windows) {
                switch (native.WaitForSingleObject(pid, 0)) {
                    0 => {
                        // Read full 32-bit NTSTATUS/exit code before wait() closes the handle.
                        var raw_code: u32 = 0xFFFFFFFF;
                        _ = native.GetExitCodeProcess(pid, &raw_code);
                        _ = try child.wait(io);
                        status_bits = @bitCast(raw_code);
                        reaped = true;
                        _ = recording.point(.host, "worker.exit", worker, trace.Exit.of(raw_code));
                    },
                    258 => {},
                    else => return error.CannotWaitForSuiteWorker,
                }
            } else {
                const waited = std.c.waitpid(pid, &status_bits, std.c.W.NOHANG);
                if (waited == pid) {
                    child.id = null;
                    reaped = true;
                    _ = recording.point(.host, "worker.exit", worker, trace.Exit.of(@bitCast(status_bits)));
                    _ = std.c.kill(group, .KILL);
                } else if (waited < 0 and std.posix.errno(waited) != .INTR) return error.CannotWaitForSuiteWorker;
            }
        }
        if (child.id != null and stopped == null) {
            if (wasInterrupted()) {
                stopped = interrupted_text;
            } else if (deadline_ms) |timeout| {
                if (elapsed(started) >= timeout) {
                    timed_out = true;
                    stopped = "Target exceeded its deadline";
                }
            }
            if (stopped != null) {
                // Windows stops reading here and the job kills the worker when
                // this function returns; say how much telemetry is left behind.
                if (native.windows) unread = native.pipeUnread(stream);
                _ = recording.point(.host, "worker.stop", worker, .{ .reason = if (timed_out) "deadline" else "interrupt", .unread_bytes = unread });
                if (native.windows) break;
                _ = std.c.kill(group, .KILL);
            }
        }
        const n = if (native.windows) blk: {
            const got = native.star_read_pipe(stream, &chunk, chunk.len);
            if (got == -2) {
                if (child.id == null) break;
                native.Sleep(2);
                continue;
            }
            break :blk got;
        } else blk: {
            var pfd: [1]std.c.pollfd = .{.{ .fd = if (pipe_open) stream else -1, .events = std.c.POLL.IN, .revents = 0 }};
            if (!pipe_open and child.id == null) break;
            // Not past the deadline, or a worker that ends after it would pass.
            const left = if (stopped == null) if (deadline_ms) |timeout| timeout -| elapsed(started) else 100 else 100;
            const ready = std.c.poll(&pfd, 1, @intCast(std.math.clamp(left, 1, 100)));
            if (ready < 0) {
                if (std.posix.errno(ready) == .INTR) continue;
                return error.CannotPollTelemetry;
            }
            if (ready == 0) continue;
            const read = std.c.read(stream, &chunk, chunk.len);
            if (read < 0 and std.posix.errno(read) == .INTR) continue;
            break :blk read;
        };
        if (n < 0) return error.CannotReadTelemetry;
        if (n == 0) {
            pipe_open = false;
            continue;
        }
        try pending.appendSlice(gpa, chunk[0..@intCast(n)]);
        var consumed: usize = 0;
        while (pending.items.len - consumed >= wire.header_size) {
            const header = pending.items[consumed..][0..wire.header_size];
            const tag_number = std.mem.readInt(u32, header[0..4], .little);
            const length = std.mem.readInt(u32, header[4..8], .little);
            const tag = std.enums.fromInt(wire.Tag, tag_number) orelse {
                _ = recording.point(.host, "stream.invalid", worker, .{ .@"error" = "InvalidTelemetryTag", .tag_number = tag_number, .len = length });
                return error.InvalidTelemetryTag;
            };
            if (length > wire.max_payload) {
                _ = recording.point(.host, "stream.invalid", worker, .{ .@"error" = "TelemetryTooLarge", .tag_number = tag_number, .len = length });
                return error.TelemetryTooLarge;
            }
            const end = consumed + wire.header_size + length;
            if (end > pending.items.len) break;
            const payload = pending.items[consumed + wire.header_size .. end];
            const frame = recording.frameBegin(worker, tag, payload, relay_app_events);
            frames += 1;
            on_frame(ctx, tag, payload) catch |err| {
                recording.frameEnd(frame, err);
                record_error = try std.fmt.allocPrint(a, "Could not record {s}: {s}", .{ @tagName(tag), @errorName(err) });
                stopped = record_error;
                _ = recording.point(.host, "worker.stop", worker, .{ .reason = "record_error" });
                if (!native.windows) _ = std.c.kill(group, .KILL);
                break;
            };
            recording.frameEnd(frame, null);
            consumed = end;
        }
        if (consumed != 0) {
            std.mem.copyForwards(u8, pending.items[0..], pending.items[consumed..]);
            pending.items.len -= consumed;
        }
        if (record_error != null) break;
    }
    const bits: u32 = @bitCast(status_bits);
    if (reaped and stopped == null and endedByInterrupt(native.windows, bits, wasInterrupted())) stopped = interrupted_text;
    const diagnostic = if (stopped == null and exited(bits) and exitStatus(bits) == 0) null else workerDiagnostic(a, io, log_path, log_fd);
    _ = recording.point(.host, "stream.end", worker, .{ .truncated = pending.items.len != 0, .pending_bytes = pending.items.len, .frames = frames, .unread_bytes = unread });
    return .{
        .status_bits = status_bits,
        .stopped = stopped,
        .timed_out = timed_out,
        .truncated_frame = pending.items.len != 0,
        .diagnostic = if (diagnostic) |said| said.text else null,
        .named = if (diagnostic) |said| said.named else false,
        .duration_ms = elapsed(start_ns),
        .record_error = record_error,
        .reaped = reaped,
        .frames = frames,
    };
}

const IngestSink = struct {
    a: Allocator,
    database: *db.Database,
    target_id: i64,
    state: ingest.State,
    saw_model_runs: bool = false,

    fn onFrame(self: *IngestSink, tag: wire.Tag, payload: []const u8) !void {
        if (tag == .model_runs) self.saw_model_runs = true;
        try self.state.record(self.database, self.target_id, tag, payload);
    }
};

fn synthesizeModelCrash(a: Allocator, database: *db.Database, state: *ingest.State, target_id: i64, health: *const quality.Health) !?[]const u8 {
    if (health.breadcrumb_length < 21 or health.breadcrumb_sequence % 2 != 0) return null;
    const count: usize = @intCast(@min(health.breadcrumb_length, health.breadcrumb.len));
    const snap = quality.parseModelSnapshot(health.breadcrumb[0..count]) orelse return null;

    const run_json = try std.json.Stringify.valueAlloc(a, .{
        .mode = "bfs_search",
        .verdict = "Crashed",
        .extent = "Counterexample",
        .max_depth_reached = snap.depth,
    }, .{});
    try state.record(database, target_id, .model_runs, run_json);

    var events: std.ArrayList([]const u8) = .empty;
    var ev_it = std.mem.splitScalar(u8, snap.trace, '\n');
    while (ev_it.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len > 0) try events.append(a, trimmed);
    }

    const rule_label = try std.fmt.allocPrint(a, "crash ({s})", .{snap.phaseName()});
    const state_json = if (snap.state.len > 0) try std.json.Stringify.valueAlloc(a, snap.state, .{}) else "\"<init>\"";
    const crashed_json = "\"<crashed>\"";
    const init_json = "\"<init>\"";
    const mid_json = "\"...\"";

    const StepPayload = struct {
        trace_id: i64 = 1,
        trace_purpose: []const u8 = "crash_trace",
        rule_name: []const u8,
        step_idx: usize,
        event_name: ?[]const u8,
        state_before_json: []const u8,
        state_after_json: []const u8,
        diff_json: []const u8 = "{}",
        enabled_events_json: []const u8 = "[]",
        disabled_events_json: []const u8 = "[]",
        rules_triggered_json: []const u8 = "[]",
    };

    const emitStep = struct {
        fn call(alloc: Allocator, db_ptr: *db.Database, st: *ingest.State, tid: i64, row: StepPayload) !void {
            const payload = try std.json.Stringify.valueAlloc(alloc, row, .{});
            try st.record(db_ptr, tid, .model_trace_steps, payload);
        }
    }.call;

    if (events.items.len == 0 and snap.event.len == 0) {
        try emitStep(a, database, state, target_id, .{
            .rule_name = rule_label,
            .step_idx = 0,
            .event_name = null,
            .state_before_json = if (snap.state.len > 0) state_json else init_json,
            .state_after_json = crashed_json,
        });
    } else if (events.items.len == 0) {
        try emitStep(a, database, state, target_id, .{
            .rule_name = rule_label,
            .step_idx = 0,
            .event_name = null,
            .state_before_json = if (snap.state.len > 0) state_json else init_json,
            .state_after_json = if (snap.state.len > 0) state_json else init_json,
        });
        try emitStep(a, database, state, target_id, .{
            .rule_name = rule_label,
            .step_idx = 1,
            .event_name = snap.event,
            .state_before_json = if (snap.state.len > 0) state_json else init_json,
            .state_after_json = crashed_json,
        });
    } else {
        try emitStep(a, database, state, target_id, .{
            .rule_name = rule_label,
            .step_idx = 0,
            .event_name = null,
            .state_before_json = init_json,
            .state_after_json = mid_json,
        });
        for (events.items, 1..) |ev, step_idx| {
            const is_last_prefix = step_idx == events.items.len;
            const after_s = if (is_last_prefix and snap.event.len == 0)
                crashed_json
            else if (is_last_prefix and snap.state.len > 0)
                state_json
            else
                mid_json;
            const before_s = if (is_last_prefix and snap.event.len == 0 and snap.state.len > 0) state_json else mid_json;
            try emitStep(a, database, state, target_id, .{
                .rule_name = rule_label,
                .step_idx = step_idx,
                .event_name = ev,
                .state_before_json = before_s,
                .state_after_json = after_s,
            });
        }
        if (snap.event.len > 0) {
            try emitStep(a, database, state, target_id, .{
                .rule_name = rule_label,
                .step_idx = events.items.len + 1,
                .event_name = snap.event,
                .state_before_json = if (snap.state.len > 0) state_json else mid_json,
                .state_after_json = crashed_json,
            });
        }
    }

    const summary = if (snap.event.len > 0)
        try std.fmt.allocPrint(a, "Crashed during {s} at depth {d} on {s}", .{ snap.phaseName(), snap.depth, snap.event })
    else
        try std.fmt.allocPrint(a, "Crashed during {s} at depth {d}", .{ snap.phaseName(), snap.depth });

    const note_json = try std.json.Stringify.valueAlloc(a, .{
        .severity = "error",
        .code = "model_crash_recovered",
        .trust_level = "full",
        .message = summary,
        .details = .{
            .phase = snap.phaseName(),
            .depth = snap.depth,
            .state = snap.state,
            .event = snap.event,
        },
    }, .{});
    try state.record(database, target_id, .worker_note, note_json);
    return summary;
}

const TraceStepSummary = struct {
    trace_id: i64,
    step_idx: i64,
    event_name: ?[]const u8 = null,
};

const MutantCapture = struct {
    a: Allocator,
    verdict: ?u8 = null,
    model_verdict: ?[]const u8 = null,
    model_extent: ?[]const u8 = null,
    model_states: ?i64 = null,
    model_steps: ?i64 = null,
    model_depth: ?i64 = null,
    blamed_rules: std.ArrayList([]const u8) = .empty,
    blamed_trace_id: ?i64 = null,
    trace_steps: std.ArrayList(TraceStepSummary) = .empty,

    fuzz_outcome: ?[]const u8 = null,
    fuzz_finding_kind: ?[]const u8 = null,
    fuzz_signal: ?i64 = null,
    fuzz_error_message: ?[]const u8 = null,
    fuzz_primary_rule: ?[]const u8 = null,
    fuzz_witness_sha: ?[]const u8 = null,
    fuzz_attempted: ?i64 = null,
    witnesses: std.StringHashMapUnmanaged([]const u8) = .empty,
    shown_texts: std.StringHashMapUnmanaged([]const u8) = .empty,
    last_error_note: ?[]const u8 = null,

    fn jsonStr(val: std.json.Value, key: []const u8) ?[]const u8 {
        if (val != .object) return null;
        const field = val.object.get(key) orelse return null;
        return if (field == .string) field.string else null;
    }

    fn jsonInt(val: std.json.Value, key: []const u8) ?i64 {
        if (val != .object) return null;
        const field = val.object.get(key) orelse return null;
        return switch (field) {
            .integer => field.integer,
            .number_string, .string => |t| std.fmt.parseInt(i64, t, 10) catch null,
            .bool => @intFromBool(field.bool),
            else => null,
        };
    }

    fn terminationSignal(value: std.json.Value) ?i64 {
        if (value != .object) return null;
        return jsonInt(value.object.get("termination") orelse return null, "signal");
    }

    fn onFrame(self: *MutantCapture, tag: wire.Tag, payload: []const u8) !void {
        switch (tag) {
            .fuzz_witness => {
                const raw = try self.a.dupe(u8, payload);
                const hex = try self.a.dupe(u8, &std.fmt.bytesToHex(&hash(raw), .lower));
                try self.witnesses.put(self.a, hex, raw);
                return;
            },
            .profile_witness => return,
            else => {},
        }
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, self.a, payload, .{ .allocate = .alloc_always, .max_value_len = payload.len, .parse_numbers = false });
        switch (tag) {
            .verdict => {
                if (self.verdict != null) return error.DuplicateVerdict;
                const v = switch (parsed) {
                    .integer => parsed.integer,
                    .number_string, .string => |t| try std.fmt.parseInt(i64, t, 10),
                    else => return error.BadVerdict,
                };
                self.verdict = std.math.cast(u8, v) orelse return error.BadVerdict;
            },
            .model_runs => {
                self.model_verdict = jsonStr(parsed, "verdict");
                self.model_extent = jsonStr(parsed, "extent");
                self.model_states = jsonInt(parsed, "total_states");
                self.model_steps = jsonInt(parsed, "total_steps");
                self.model_depth = jsonInt(parsed, "max_depth_reached");
            },
            .model_rules => {
                const name = jsonStr(parsed, "name") orelse return;
                const blamed = (jsonInt(parsed, "blamed") orelse 0) != 0;
                const verdict = jsonStr(parsed, "verdict") orelse "";
                if (blamed or std.mem.eql(u8, verdict, "violated") or std.mem.eql(u8, verdict, "unfulfilled") or std.mem.eql(u8, verdict, "unreached") or (std.mem.eql(u8, verdict, "unreached_bounded") and std.mem.eql(u8, self.model_verdict orelse "", "Unreached")) or std.mem.eql(u8, verdict, "failed")) {
                    try self.blamed_rules.append(self.a, name);
                    if (self.blamed_trace_id == null) self.blamed_trace_id = jsonInt(parsed, "shortest_trace_id");
                }
            },
            .model_trace_steps => {
                const tid = jsonInt(parsed, "trace_id") orelse return;
                const step = jsonInt(parsed, "step_idx") orelse return;
                try self.trace_steps.append(self.a, .{
                    .trace_id = tid,
                    .step_idx = step,
                    .event_name = jsonStr(parsed, "event_name"),
                });
            },
            .fuzz_tick => {
                self.fuzz_attempted = jsonInt(parsed, "attempted") orelse self.fuzz_attempted;
            },
            .fuzz_witness_text => {
                const sha = jsonStr(parsed, "sha256") orelse return;
                const txt = jsonStr(parsed, "shown_text") orelse return;
                try self.shown_texts.put(self.a, sha, txt);
            },
            .fuzz_report => {
                self.fuzz_outcome = jsonStr(parsed, "outcome");
                self.fuzz_error_message = jsonStr(parsed, "error_message");
                if (parsed == .object) {
                    if (parsed.object.get("exploration")) |exp| {
                        self.fuzz_attempted = jsonInt(exp, "attempted") orelse self.fuzz_attempted;
                        if (jsonStr(exp, "finding_kind")) |fk| {
                            self.fuzz_finding_kind = fk;
                            self.fuzz_signal = terminationSignal(exp);
                            self.fuzz_witness_sha = jsonStr(exp, "original_input_sha256");
                        }
                    }
                    if (parsed.object.get("examples")) |ex_arr| if (ex_arr == .array) {
                        for (ex_arr.array.items) |ex| {
                            const out = jsonStr(ex, "outcome") orelse "passed";
                            if (!std.mem.eql(u8, out, "passed")) {
                                if (self.fuzz_finding_kind == null) {
                                    self.fuzz_finding_kind = jsonStr(ex, "finding_kind") orelse out;
                                    self.fuzz_signal = terminationSignal(ex);
                                }
                                self.fuzz_primary_rule = self.fuzz_primary_rule orelse jsonStr(ex, "name");
                                self.fuzz_witness_sha = self.fuzz_witness_sha orelse jsonStr(ex, "input_sha256");
                                break;
                            }
                        }
                    };
                }
            },
            .worker_note => {
                const sev = jsonStr(parsed, "severity") orelse "info";
                if (std.mem.eql(u8, sev, "error") or std.mem.eql(u8, sev, "warning")) {
                    self.last_error_note = jsonStr(parsed, "message");
                }
            },
            else => {},
        }
    }

    fn formatTraceText(self: *const MutantCapture, trace_id_opt: ?i64) !struct { len: ?i64, text: ?[]const u8 } {
        const wanted = trace_id_opt orelse if (self.trace_steps.items.len > 0) self.trace_steps.items[0].trace_id else return .{ .len = null, .text = null };
        var events: std.ArrayList([]const u8) = .empty;
        var max_step: i64 = 0;
        var any = false;
        for (self.trace_steps.items) |step| {
            if (step.trace_id != wanted) continue;
            any = true;
            if (step.step_idx > max_step) max_step = step.step_idx;
            if (step.step_idx > 0) if (step.event_name) |ev| try events.append(self.a, ev);
        }
        if (!any) return .{ .len = null, .text = null };
        if (events.items.len == 0) return .{ .len = max_step, .text = null };
        return .{
            .len = max_step,
            .text = try std.fmt.allocPrint(self.a, "[{s}]", .{try std.mem.join(self.a, ", ", events.items)}),
        };
    }
};

const MutantRow = struct {
    slot: u64,
    name: []const u8,
    outcome: []const u8,
    kill_kind: ?[]const u8 = null,
    primary_rule: ?[]const u8 = null,
    blamed_rules_json: ?[]const u8 = null,
    trace_len: ?i64 = null,
    states_visited: ?i64 = null,
    steps_checked: ?i64 = null,
    duration_ms: u64 = 0,
    phase: ?[]const u8 = null,
    witness_bytes: ?[]const u8 = null,
    witness_sha256: ?[]const u8 = null,
    witness_text: ?[]const u8 = null,
    error_message: ?[]const u8 = null,
};

pub const MutationOutcome = enum { Killed, KilledByCrash, Survived, BoundedMiss, TimedOut, InvalidReduction, Inconclusive, NotTried, Error };

// A breadcrumb shows how far a worker got. Only a Roc failure diagnostic
// and the matching exit status establish that the worker crashed in Roc.
fn workerOutcome(stats: StreamStats, cap: *const MutantCapture) ?MutationOutcome {
    if (stats.timed_out) return .TimedOut;
    if (stats.stopped != null or stats.record_error != null or stats.truncated_frame) return .Error;
    const bits: u32 = @bitCast(stats.status_bits);
    if (!exited(bits)) return .Error;
    const code = exitStatus(bits);
    const diagnostic = stats.diagnostic orelse "";
    if (cap.verdict == null and cap.model_verdict == null and cap.fuzz_outcome == null and code == 1 and !std.mem.startsWith(u8, diagnostic, "[roc crashed] out of memory") and
        (std.mem.startsWith(u8, diagnostic, "[roc crashed]") or std.mem.startsWith(u8, diagnostic, "[roc expect failed]"))) return .KilledByCrash;
    if (cap.verdict == null and std.mem.startsWith(u8, diagnostic, quality.time_limit.mark)) return .TimedOut;
    if (cap.verdict == null and std.mem.startsWith(u8, diagnostic, quality.time_limit.held_mark)) return .Inconclusive;
    const verdict = cap.verdict orelse return .Error;
    const expected: u8 = verdictExit(verdict) orelse if (verdict == 3) 2 else return .Error;
    if (code != expected) return .Error;
    return null;
}

fn modelOutcome(stats: StreamStats, cap: *const MutantCapture) MutationOutcome {
    if (workerOutcome(stats, cap)) |outcome| return outcome;
    const verdict = cap.model_verdict orelse return .Error;
    if (std.mem.eql(u8, verdict, "PorUnsound") or std.mem.eql(u8, verdict, "KeyCollision")) return .InvalidReduction;
    if (cap.verdict == 2) {
        for ([_][]const u8{ "Violated", "Deadlock", "Stranded", "Unfulfilled" }) |finding| {
            if (std.mem.eql(u8, verdict, finding)) return .Killed;
        }
        return .Error;
    }
    const extent = cap.model_extent orelse return .Error;
    const exhausted = std.mem.eql(u8, extent, "Exhausted");
    const bounded = std.mem.eql(u8, extent, "Bounded");
    const conditional = std.mem.eql(u8, extent, "Conditional");
    if (std.mem.eql(u8, verdict, "Unreached") and cap.verdict == 1) {
        if (exhausted) return .Killed;
        if (bounded or conditional) return .BoundedMiss;
    }
    // Nothing happened that the rules could test: neither killed nor survived.
    if (cap.verdict == 1 and (std.mem.eql(u8, verdict, "Vacuous") or (std.mem.eql(u8, verdict, "Holds") and bounded))) return .Inconclusive;
    if (std.mem.eql(u8, verdict, "Holds")) {
        if (exhausted and cap.verdict == 0) return .Survived;
        if ((bounded and cap.verdict == 4) or (conditional and cap.verdict == 1)) return .Inconclusive;
    }
    return .Error;
}

fn fuzzOutcome(stats: StreamStats, cap: *const MutantCapture) MutationOutcome {
    if (workerOutcome(stats, cap)) |outcome| return outcome;
    const result = cap.fuzz_outcome orelse return .Error;
    if (std.mem.eql(u8, result, "passed") and (cap.verdict == 0 or cap.verdict == 5)) return .Survived;
    if (std.mem.eql(u8, result, "inconclusive") and cap.verdict == 1) return .Inconclusive;
    // It has no example, so the other phases decide.
    if (std.mem.eql(u8, result, "nothing_to_check") and cap.verdict == 6) return .NotTried;
    if (!std.mem.eql(u8, result, "finding") or cap.verdict != 2) return .Error;
    const kind = cap.fuzz_finding_kind orelse return .Error;
    if (std.mem.eql(u8, kind, "roc_crash")) return .KilledByCrash;
    if (std.mem.eql(u8, kind, "native_crash")) {
        // The fuzz child labels any signal a native crash, including
        // external stops. Only accept a reported fault signal.
        const signal = cap.fuzz_signal orelse return .Error;
        const raw: u32 = @intCast(signal);
        // The report of a Windows worker has the whole exit status here.
        const status: exit_cause.Status = if (native.windows and raw > 255) .{ .exit = raw } else .{ .signal = raw };
        return if (exit_cause.isFault(status)) .KilledByCrash else .Error;
    }
    // A timeout is processor time of the input's own, so a busy machine cannot
    // cause it.
    for ([_][]const u8{ "assertion", "trace_violation", "performance_budget", "leak", "timeout" }) |finding| {
        if (std.mem.eql(u8, kind, finding)) return .Killed;
    }
    // Rejected inputs, invalid observations and missing diagnostics
    // provide no evidence that the seeded defect was detected.
    return .Error;
}

/// What the property without a mutant does with the input that a mutant failed
/// on. Only an input that passes there shows that the mutant was noticed.
const Original = struct {
    a: Allocator,
    io: std.Io,
    exe: []const u8,
    selector: []const u8,
    /// Where its files go, as a prefix.
    scratch: []const u8,
    started: u64,
    timeout: ?u64,
    /// The inputs that passed there before the first mutant ran.
    passed: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    /// How it fails on an input that a mutant failed on, the first time.
    failure: ?[]const u8 = null,

    fn addPassed(self: *Original, directory: []const u8) !void {
        for (try exampleFiles(self.a, self.io, directory)) |path| {
            const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(quality.max_input_len)) catch continue;
            try self.passed.put(self.a, hash(raw), {});
        }
    }

    /// Null when the mutant that failed is killed by one of `paths`, or why it
    /// stays undecided.
    fn objection(self: *Original, mutant: []const u8, slot: u64, outcome: MutationOutcome, cap: *const MutantCapture, paths: []const []const u8) !?[]const u8 {
        var unknown: std.ArrayList([]const u8) = .empty;
        for (paths) |path| {
            const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(quality.max_input_len)) catch return "The input that the mutant failed on was not kept, so it was not tried without the mutant";
            if (!self.passed.contains(hash(raw))) try unknown.append(self.a, path);
        }
        if (paths.len == 0) return "The input that the mutant failed on was not kept, so it was not tried without the mutant";
        if (unknown.items.len == 0) return null;
        // It may be as slow without the mutant, and would take as long again.
        if (ranOutOfTime(outcome, cap)) return "It ran out of time on an input that was not tried without the mutant";
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.a, &.{ self.exe, "__suite_worker", "replay" });
        try argv.appendSlice(self.a, unknown.items);
        try argv.appendSlice(self.a, &.{ self.selector, "--mutant=0", try std.fmt.allocPrint(self.a, "--report-dir={s}-{d}-original", .{ self.scratch, slot }) });
        var without = MutantCapture{ .a = self.a };
        const log = try std.fmt.allocPrintSentinel(self.a, "{s}-{d}-original.log", .{ self.scratch, slot }, 0);
        const stats = try spawnStreamWorker(self.a, self.io, argv.items, log, self.started, self.timeout, true, &without, MutantCapture.onFrame);
        const said = stats.stopped orelse stats.diagnostic orelse without.fuzz_error_message orelse without.fuzz_finding_kind orelse without.last_error_note;
        switch (fuzzOutcome(stats, &without)) {
            .Survived => {
                for (unknown.items) |path| if (std.Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(quality.max_input_len))) |raw| try self.passed.put(self.a, hash(raw), {}) else |_| {};
                return null;
            },
            .Killed, .KilledByCrash => {
                const how = std.mem.trimEnd(u8, said orelse "", "\r\n");
                if (self.failure == null) self.failure = try std.fmt.allocPrint(self.a, "The original fails on an input that `{s}` failed on{s}{s}", .{ mutant, if (how.len == 0) "" else ": ", how });
                return try std.fmt.allocPrint(self.a, "The original fails on this input too{s}{s}", .{ if (how.len == 0) "" else ": ", how });
            },
            else => |other| return try std.fmt.allocPrint(self.a, "The original did not pass on this input: {s}", .{said orelse @tagName(other)}),
        }
    }
};

fn ranOutOfTime(outcome: MutationOutcome, cap: *const MutantCapture) bool {
    return outcome == .Killed and std.mem.eql(u8, cap.fuzz_finding_kind orelse "", "timeout");
}

/// The examples that a worker wrote to its report directory, those before the
/// one it ended on and that one.
fn exampleFiles(a: Allocator, io: std.Io, directory: []const u8) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    var dir = std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true }) catch return paths.items;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, "example-") or !std.mem.endsWith(u8, entry.name, ".bin")) continue;
        try paths.append(a, try std.fs.path.join(a, &.{ directory, entry.name }));
    }
    return paths.items;
}

/// The worker holds itself to its processor time (`--time-limit`). The suite
/// goes by the clock, and only for one that no longer does.
fn modelDeadline(started: u64, timeout: ?u64, seconds: u64) u64 {
    return @min(timeout orelse std.math.maxInt(u64), elapsed(started) +| quality.time_limit.patience(seconds *| 1000) +| 5000);
}

fn collectMutantSeeds(a: Allocator, io: std.Io, scratch: []const u8, baseline_dir: []const u8, paired_name: []const u8) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    var seen: std.AutoHashMapUnmanaged([32]u8, void) = .empty;
    const dirs = [_]?[]const u8{
        baseline_dir,
        if (paired_name.len > 0) try std.fmt.allocPrint(a, "{s}/corpus-{s}", .{ scratch, std.fmt.bytesToHex(&hash(paired_name), .lower) }) else null,
    };
    for (dirs, 0..) |dir_opt, dir_idx| {
        const dir_path = dir_opt orelse continue;
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (dir_idx == 0 and (!std.mem.startsWith(u8, entry.name, "example-") or !std.mem.endsWith(u8, entry.name, ".bin"))) continue;
            const full = try std.fs.path.join(a, &.{ dir_path, entry.name });
            const raw = std.Io.Dir.cwd().readFileAlloc(io, full, std.heap.c_allocator, .limited(quality.max_input_len)) catch continue;
            defer std.heap.c_allocator.free(raw);
            const entry_seen = try seen.getOrPut(a, hash(raw));
            if (entry_seen.found_existing) continue;
            try paths.append(a, full);
        }
    }
    return paths.items;
}

fn runModelMutants(
    a: Allocator,
    io: std.Io,
    exe: []const u8,
    scratch: []const u8,
    member: Member,
    database: *db.Database,
    options: Options,
    started: u64,
    host: Host,
) !Result {
    const count_fn = host.mutant_count orelse return .{ .status = .@"error", .summary = "Host does not provide mutant count" };
    const name_fn = host.mutant_name orelse return .{ .status = .@"error", .summary = "Host does not provide mutant names" };
    const mutant_count = count_fn(member.host_index);
    const seconds_per_mutant = if (host.mutant_seconds) |sf| sf(member.host_index) else 5;
    const paired_name = if (host.paired_target) |pf| pf(a, member.host_index) else "";
    const selector = try std.fmt.allocPrint(a, "--target={s}", .{member.name});

    var state: ingest.State = .{};
    defer state.deinit();

    // Step 1: baseline slot 0 must pass cleanly before auditing mutants.
    const base_health_path = try std.fmt.allocPrint(a, "{s}/mutant-{d}-0.shared", .{ scratch, member.id });
    const base_mapping = try quality.createHealth(a, base_health_path);
    defer base_mapping.unmap();
    var base_cap = MutantCapture{ .a = a };
    const base_log = try std.fmt.allocPrintSentinel(a, "{s}/mutant-{d}-0.log", .{ scratch, member.id }, 0);
    const base_argv = [_][]const u8{ exe, "__suite_worker", "__suite_verify", selector, "--mutant=0", try std.fmt.allocPrint(a, "--health={s}", .{base_health_path}) };
    const base_stats = try spawnStreamWorker(a, io, &base_argv, base_log, started, options.timeout, true, &base_cap, MutantCapture.onFrame);
    const base_result = modelOutcome(base_stats, &base_cap);
    const base_ok = base_result == .Survived;
    const base_status_str = if (base_ok) "Holds" else if (base_cap.model_verdict != null and std.mem.eql(u8, base_cap.model_verdict.?, "Vacuous")) "Vacuous" else if (base_result == .Inconclusive or base_result == .BoundedMiss) base_cap.model_extent.? else base_stats.stopped orelse base_stats.diagnostic orelse base_cap.model_verdict orelse @tagName(base_result);

    if (!base_ok) {
        const sum_json = try std.json.Stringify.valueAlloc(a, .{
            .mode = "model_mutants",
            .baseline_ok = false,
            .baseline_status = base_status_str,
            .baseline_duration_ms = base_stats.duration_ms,
            .total_mutants = mutant_count,
            .killed_mutants = @as(u64, 0),
            .survived_mutants = @as(u64, 0),
            .crashed_mutants = @as(u64, 0),
            .errored_mutants = @as(u64, 0),
            .mutation_score_pct = @as(?f64, null),
            .seconds_per_mutant = seconds_per_mutant,
            .paired_target_name = paired_name,
        }, .{});
        try state.record(database, member.id, .mutant_summary, sum_json);
        return .{ .status = if (base_result == .Inconclusive or base_result == .BoundedMiss) .inconclusive else .@"error", .summary = try std.fmt.allocPrint(a, "Baseline failed or incomplete ({s}), skipped {d} mutants", .{ base_status_str, mutant_count }), .stopped_by = baselineStop(base_stats) };
    }

    var rows: std.ArrayList(MutantRow) = .empty;
    var killed: u64 = 0;
    var survived: u64 = 0;
    var crashed: u64 = 0;
    var errored: u64 = 0;
    var inconclusive: u64 = 0;
    var first_survivor: ?[]const u8 = null;

    var slot: u64 = 1;
    while (slot <= mutant_count) : (slot += 1) {
        const mname = name_fn(a, member.host_index, slot);
        if (wasInterrupted() or (options.timeout != null and elapsed(started) >= options.timeout.?)) {
            errored += 1;
            try rows.append(a, .{ .slot = slot, .name = mname, .outcome = "Error", .phase = "skipped", .error_message = "Suite interrupted or deadline reached before launch" });
            continue;
        }
        const hpath = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}.shared", .{ scratch, member.id, slot });
        const mapping = try quality.createHealth(a, hpath);
        defer mapping.unmap();
        var cap = MutantCapture{ .a = a };
        const mlog = try std.fmt.allocPrintSentinel(a, "{s}/mutant-{d}-{d}.log", .{ scratch, member.id, slot }, 0);
        const margv = [_][]const u8{
            exe,
            "__suite_worker",
            "__suite_verify",
            selector,
            try std.fmt.allocPrint(a, "--mutant={d}", .{slot}),
            try std.fmt.allocPrint(a, "--health={s}", .{hpath}),
            try std.fmt.allocPrint(a, "--time-limit={d}", .{seconds_per_mutant *| 1000}),
        };
        const stats = try spawnStreamWorker(a, io, &margv, mlog, started, modelDeadline(started, options.timeout, seconds_per_mutant), true, &cap, MutantCapture.onFrame);
        const outcome = modelOutcome(stats, &cap);
        var row: MutantRow = .{ .slot = slot, .name = mname, .outcome = @tagName(outcome), .states_visited = cap.model_states, .steps_checked = cap.model_steps, .duration_ms = stats.duration_ms, .phase = "model" };

        const h = mapping.health;
        const msnp = if (h.breadcrumb_length >= 21 and h.breadcrumb_sequence % 2 == 0)
            quality.parseModelSnapshot(h.breadcrumb[0..@intCast(@min(h.breadcrumb_length, h.breadcrumb.len))])
        else
            null;

        switch (outcome) {
            .KilledByCrash => {
                row.kill_kind = "Crashed";
                row.error_message = stats.diagnostic;
                if (msnp) |snap| {
                    row.trace_len = snap.depth;
                    row.witness_text = if (snap.event.len > 0)
                        try std.fmt.allocPrint(a, "{s} (during {s}; state: {s})", .{ snap.trace, snap.event, snap.state })
                    else
                        try std.fmt.allocPrint(a, "{s} (during {s})", .{ snap.trace, snap.phaseName() });
                }
                killed += 1;
                crashed += 1;
            },
            .Killed, .BoundedMiss => {
                row.kill_kind = if (outcome == .BoundedMiss) null else if (std.mem.eql(u8, cap.model_verdict.?, "Unreached")) "GoalUnreached" else cap.model_verdict;
                row.primary_rule = if (cap.blamed_rules.items.len > 0) cap.blamed_rules.items[0] else null;
                if (cap.blamed_rules.items.len > 0) row.blamed_rules_json = try std.json.Stringify.valueAlloc(a, cap.blamed_rules.items, .{});
                const tr = try cap.formatTraceText(cap.blamed_trace_id);
                row.trace_len = tr.len;
                row.witness_text = tr.text;
                if (outcome == .Killed) {
                    killed += 1;
                } else {
                    row.error_message = cap.model_extent;
                    inconclusive += 1;
                }
            },
            .Survived => {
                survived += 1;
                if (first_survivor == null) first_survivor = mname;
            },
            .Inconclusive => {
                row.error_message = if (cap.model_verdict) |verdict| (if (std.mem.eql(u8, verdict, "Vacuous")) verdict else cap.model_extent) else stats.diagnostic;
                inconclusive += 1;
            },
            .InvalidReduction, .TimedOut, .NotTried, .Error => {
                row.error_message = stats.stopped orelse stats.diagnostic orelse cap.last_error_note orelse cap.model_verdict orelse "Invalid or missing mutant verdict";
                errored += 1;
            },
        }
        try rows.append(a, row);
    }

    for (rows.items) |row| {
        const res_json = try std.json.Stringify.valueAlloc(a, .{
            .slot = row.slot,
            .name = row.name,
            .outcome = row.outcome,
            .kill_kind = row.kill_kind,
            .primary_rule = row.primary_rule,
            .blamed_rules_json = row.blamed_rules_json,
            .trace_len = row.trace_len,
            .states_visited = row.states_visited,
            .steps_checked = row.steps_checked,
            .duration_ms = row.duration_ms,
            .phase = row.phase,
            .witness_text = row.witness_text,
            .error_message = row.error_message,
        }, .{});
        try state.record(database, member.id, .mutant_result, res_json);
    }

    const score: ?f64 = if (mutant_count == 0 or untried(rows.items) > 0) null else @as(f64, @floatFromInt(killed)) * 100.0 / @as(f64, @floatFromInt(mutant_count));
    const sum_json = try std.json.Stringify.valueAlloc(a, .{
        .mode = "model_mutants",
        .baseline_ok = true,
        .baseline_status = base_status_str,
        .baseline_duration_ms = base_stats.duration_ms,
        .total_mutants = mutant_count,
        .killed_mutants = killed,
        .survived_mutants = survived,
        .crashed_mutants = crashed,
        .errored_mutants = errored,
        .mutation_score_pct = score,
        .seconds_per_mutant = seconds_per_mutant,
        .paired_target_name = paired_name,
    }, .{});
    try state.record(database, member.id, .mutant_summary, sum_json);

    if (mutant_count == 0) {
        const msg = "Mutant target declared zero mutants.";
        try state.record(database, member.id, .worker_note, try std.json.Stringify.valueAlloc(a, .{ .severity = "caveat", .code = "empty_mutant_inventory", .trust_level = "caveat", .message = msg }, .{}));
        return .{ .status = .inconclusive, .summary = msg };
    }
    if (errored > 0) {
        return .{ .status = .@"error", .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed ({s})", .{ killed, mutant_count, try missing(a, rows.items, errored) }), .stopped_by = mutantStop(rows.items, errored) };
    }
    if (survived > 0) {
        return .{ .status = .finding, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed ({d} survived, first {s})", .{ killed, mutant_count, survived, first_survivor.? }) };
    }
    if (inconclusive > 0) {
        return .{ .status = .inconclusive, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed ({d} inconclusive)", .{ killed, mutant_count, inconclusive }) };
    }
    return .{ .status = .verified, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed (100.0%)", .{ killed, mutant_count }) };
}

fn runFuzzMutants(
    a: Allocator,
    io: std.Io,
    exe: []const u8,
    scratch: []const u8,
    member: Member,
    database: *db.Database,
    options: Options,
    started: u64,
    host: Host,
) !Result {
    const count_fn = host.mutant_count orelse return .{ .status = .@"error", .summary = "Host does not provide mutant count" };
    const name_fn = host.mutant_name orelse return .{ .status = .@"error", .summary = "Host does not provide mutant names" };
    const mutant_count = count_fn(member.host_index);
    const seconds_per_mutant: u64 = if (host.mutant_seconds) |sf| sf(member.host_index) else 5;
    const paired_name = if (host.paired_target) |pf| pf(a, member.host_index) else "";
    const selector = try std.fmt.allocPrint(a, "--target={s}", .{member.name});

    var state: ingest.State = .{};
    defer state.deinit();

    // Step 1: baseline slot 0 check must pass before mutating.
    const base_dir = try std.fmt.allocPrint(a, "{s}/mutant-{d}-0", .{ scratch, member.id });
    const base_no_base = try std.fmt.allocPrint(a, "{s}/mutant-{d}-0-nobase.json", .{ scratch, member.id });
    var base_cap = MutantCapture{ .a = a };
    const base_log = try std.fmt.allocPrintSentinel(a, "{s}/mutant-{d}-0.log", .{ scratch, member.id }, 0);
    const base_argv = [_][]const u8{
        exe,
        "__suite_worker",
        "check",
        selector,
        "--mutant=0",
        try std.fmt.allocPrint(a, "--baseline={s}", .{base_no_base}),
        try std.fmt.allocPrint(a, "--report-dir={s}", .{base_dir}),
    };
    const base_stats = try spawnStreamWorker(a, io, &base_argv, base_log, started, options.timeout, true, &base_cap, MutantCapture.onFrame);
    const base_outcome = fuzzOutcome(base_stats, &base_cap);
    const base_ok = base_outcome == .Survived or base_outcome == .NotTried;
    const base_status_str = base_cap.fuzz_outcome orelse base_stats.stopped orelse base_stats.diagnostic orelse if (base_ok) "passed" else "failed";

    if (!base_ok) {
        const sum_json = try std.json.Stringify.valueAlloc(a, .{
            .mode = "fuzz_mutants",
            .baseline_ok = false,
            .baseline_status = base_status_str,
            .baseline_duration_ms = base_stats.duration_ms,
            .total_mutants = mutant_count,
            .killed_mutants = @as(u64, 0),
            .survived_mutants = @as(u64, 0),
            .crashed_mutants = @as(u64, 0),
            .errored_mutants = @as(u64, 0),
            .mutation_score_pct = @as(?f64, null),
            .seconds_per_mutant = seconds_per_mutant,
            .paired_target_name = paired_name,
        }, .{});
        try state.record(database, member.id, .mutant_summary, sum_json);
        return .{ .status = .@"error", .summary = try std.fmt.allocPrint(a, "Baseline failed ({s}); aborted {d} mutants", .{ base_status_str, mutant_count }), .stopped_by = baselineStop(base_stats) };
    }

    const seeds = try collectMutantSeeds(a, io, scratch, base_dir, paired_name);
    var original: Original = .{ .a = a, .io = io, .exe = exe, .selector = selector, .scratch = try std.fmt.allocPrint(a, "{s}/mutant-{d}", .{ scratch, member.id }), .started = started, .timeout = options.timeout };
    try original.addPassed(base_dir);
    var rows: std.ArrayList(MutantRow) = .empty;
    var killed: u64 = 0;
    var survived: u64 = 0;
    var crashed: u64 = 0;
    var errored: u64 = 0;
    var inconclusive: u64 = 0;
    var first_survivor: ?[]const u8 = null;
    var not_tried: u64 = 0;
    var needs_fuzz_build_caveat = false;

    var slot: u64 = 1;
    mutants: while (slot <= mutant_count) : (slot += 1) {
        const mname = name_fn(a, member.host_index, slot);
        if (wasInterrupted() or (options.timeout != null and elapsed(started) >= options.timeout.?)) {
            errored += 1;
            try rows.append(a, .{ .slot = slot, .name = mname, .outcome = "Error", .phase = "skipped", .error_message = "Suite interrupted or deadline reached before launch" });
            continue;
        }
        const mstart = profile.nowNs();
        var row: MutantRow = .{ .slot = slot, .name = mname, .outcome = "Survived", .phase = "replay" };
        var is_killed = false;

        // Phase A1: check mutant's declared examples.
        const check_dir = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}-check", .{ scratch, member.id, slot });
        const no_base = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}-nobase.json", .{ scratch, member.id, slot });
        var cap = MutantCapture{ .a = a };
        const check_log = try std.fmt.allocPrintSentinel(a, "{s}/mutant-{d}-{d}-check.log", .{ scratch, member.id, slot }, 0);
        const check_argv = [_][]const u8{
            exe,
            "__suite_worker",
            "check",
            selector,
            try std.fmt.allocPrint(a, "--mutant={d}", .{slot}),
            try std.fmt.allocPrint(a, "--baseline={s}", .{no_base}),
            try std.fmt.allocPrint(a, "--report-dir={s}", .{check_dir}),
        };
        const check_stats = try spawnStreamWorker(a, io, &check_argv, check_log, started, options.timeout, true, &cap, MutantCapture.onFrame);
        const check_outcome = fuzzOutcome(check_stats, &cap);
        const tried = check_outcome != .NotTried or seeds.len > 0;
        if (check_outcome != .Survived and check_outcome != .NotTried and check_outcome != .KilledByCrash and check_outcome != .Killed) {
            row.outcome = @tagName(check_outcome);
            row.error_message = check_stats.stopped orelse check_stats.diagnostic orelse cap.fuzz_error_message orelse cap.last_error_note orelse @tagName(check_outcome);
            if (check_outcome == .Inconclusive) inconclusive += 1 else errored += 1;
            row.duration_ms = elapsed(mstart);
            try rows.append(a, row);
            continue :mutants;
        }
        if (check_outcome != .Survived and check_outcome != .NotTried) {
            is_killed = true;
            const crash_kill = check_outcome == .KilledByCrash;
            row.outcome = @tagName(check_outcome);
            row.kill_kind = cap.fuzz_finding_kind orelse if (crash_kill) "Crashed" else "Violated";
            row.primary_rule = cap.fuzz_primary_rule;
            row.error_message = check_stats.diagnostic orelse cap.fuzz_error_message;
            if (cap.fuzz_witness_sha) |sha| {
                row.witness_sha256 = sha;
                row.witness_bytes = cap.witnesses.get(sha);
                row.witness_text = cap.shown_texts.get(sha);
            }
            if (try original.objection(mname, slot, check_outcome, &cap, try exampleFiles(a, io, check_dir))) |why| {
                row.outcome = @tagName(MutationOutcome.Inconclusive);
                row.error_message = why;
                inconclusive += 1;
                row.duration_ms = elapsed(mstart);
                try rows.append(a, row);
                continue :mutants;
            }
            if (crash_kill) crashed += 1;
            killed += 1;
        }

        // Phase A2: replay baseline/paired seeds not already covered by declared examples.
        if (!is_killed) {
            for (seeds, 0..) |seed_path, seed_idx| {
                if (wasInterrupted()) {
                    row.outcome = "Error";
                    row.error_message = "Interrupted during mutation replay";
                    errored += 1;
                    try rows.append(a, row);
                    continue :mutants;
                }
                const r_dir = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}-r-{d}", .{ scratch, member.id, slot, seed_idx });
                var r_cap = MutantCapture{ .a = a };
                const r_log = try std.fmt.allocPrintSentinel(a, "{s}/mutant-{d}-{d}-r-{d}.log", .{ scratch, member.id, slot, seed_idx }, 0);
                const r_argv = [_][]const u8{
                    exe,
                    "__suite_worker",
                    "replay",
                    seed_path,
                    selector,
                    try std.fmt.allocPrint(a, "--mutant={d}", .{slot}),
                    try std.fmt.allocPrint(a, "--report-dir={s}", .{r_dir}),
                };
                const r_stats = try spawnStreamWorker(a, io, &r_argv, r_log, started, options.timeout, true, &r_cap, MutantCapture.onFrame);
                const r_outcome = fuzzOutcome(r_stats, &r_cap);
                if (r_outcome != .Survived and r_outcome != .KilledByCrash and r_outcome != .Killed) {
                    row.outcome = @tagName(r_outcome);
                    row.error_message = r_stats.stopped orelse r_stats.diagnostic orelse r_cap.fuzz_error_message orelse r_cap.last_error_note orelse @tagName(r_outcome);
                    if (r_outcome == .Inconclusive) inconclusive += 1 else errored += 1;
                    row.duration_ms = elapsed(mstart);
                    try rows.append(a, row);
                    continue :mutants;
                }
                if (r_outcome != .Survived) {
                    is_killed = true;
                    const crash_kill = r_outcome == .KilledByCrash;
                    row.outcome = @tagName(r_outcome);
                    row.kill_kind = r_cap.fuzz_finding_kind orelse if (crash_kill) "Crashed" else "Violated";
                    row.error_message = r_stats.diagnostic orelse r_cap.fuzz_error_message;
                    row.steps_checked = @intCast(seed_idx + 1);
                    if (r_cap.fuzz_witness_sha) |sha| {
                        row.witness_sha256 = sha;
                        row.witness_bytes = r_cap.witnesses.get(sha);
                        row.witness_text = r_cap.shown_texts.get(sha);
                    }
                    if (row.witness_bytes == null) {
                        if (std.Io.Dir.cwd().readFileAlloc(io, seed_path, a, .limited(quality.max_input_len))) |raw| {
                            row.witness_bytes = raw;
                            row.witness_sha256 = try std.fmt.allocPrint(a, "{s}", .{&std.fmt.bytesToHex(&hash(raw), .lower)});
                        } else |_| {}
                    }
                    if (try original.objection(mname, slot, r_outcome, &r_cap, &.{seed_path})) |why| {
                        row.outcome = @tagName(MutationOutcome.Inconclusive);
                        row.error_message = why;
                        inconclusive += 1;
                        row.duration_ms = elapsed(mstart);
                        try rows.append(a, row);
                        continue :mutants;
                    }
                    if (crash_kill) crashed += 1;
                    killed += 1;
                    break;
                }
            }
        }

        // Phase B: bounded exploration for surviving mutants (only when --fuzz compiled).
        if (!is_killed) {
            if (host.instrumented and seconds_per_mutant > 0) {
                row.phase = "explore";
                const exp_dir = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}-explore", .{ scratch, member.id, slot });
                const m_corpus = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}-corpus", .{ scratch, member.id, slot });
                try std.Io.Dir.cwd().createDirPath(io, m_corpus);
                for (seeds, 0..) |seed_path, seed_idx| {
                    if (std.Io.Dir.cwd().readFileAlloc(io, seed_path, a, .limited(quality.max_input_len))) |raw| {
                        const dst = try std.fmt.allocPrint(a, "{s}/seed-{d}.bin", .{ m_corpus, seed_idx });
                        try quality.atomicWrite(a, dst, raw);
                    } else |_| {}
                }
                var e_cap = MutantCapture{ .a = a };
                const e_log = try std.fmt.allocPrintSentinel(a, "{s}/mutant-{d}-{d}-explore.log", .{ scratch, member.id, slot }, 0);
                const e_argv = [_][]const u8{
                    exe,
                    "__suite_worker",
                    "explore",
                    m_corpus,
                    selector,
                    try std.fmt.allocPrint(a, "--mutant={d}", .{slot}),
                    try std.fmt.allocPrint(a, "--time={d}", .{seconds_per_mutant}),
                    "--seed=1",
                    try std.fmt.allocPrint(a, "--report-dir={s}", .{exp_dir}),
                };
                const e_stats = try spawnStreamWorker(a, io, &e_argv, e_log, started, options.timeout, true, &e_cap, MutantCapture.onFrame);
                row.steps_checked = e_cap.fuzz_attempted;
                const e_outcome = fuzzOutcome(e_stats, &e_cap);
                if (e_outcome != .Survived and e_outcome != .KilledByCrash and e_outcome != .Killed) {
                    row.outcome = @tagName(e_outcome);
                    row.error_message = e_stats.stopped orelse e_stats.diagnostic orelse e_cap.fuzz_error_message orelse e_cap.last_error_note orelse @tagName(e_outcome);
                    if (e_outcome == .Inconclusive) inconclusive += 1 else errored += 1;
                    row.duration_ms = elapsed(mstart);
                    try rows.append(a, row);
                    continue :mutants;
                }
                if (e_outcome != .Survived) {
                    is_killed = true;
                    const crash_kill = e_outcome == .KilledByCrash;
                    row.outcome = @tagName(e_outcome);
                    row.kill_kind = e_cap.fuzz_finding_kind orelse if (crash_kill) "Crashed" else "Violated";
                    row.error_message = e_stats.diagnostic orelse e_cap.fuzz_error_message;
                    if (e_cap.fuzz_witness_sha) |sha| {
                        row.witness_sha256 = sha;
                        row.witness_bytes = e_cap.witnesses.get(sha);
                        row.witness_text = e_cap.shown_texts.get(sha);
                    }
                    const found: []const []const u8 = if (row.witness_bytes) |raw| found: {
                        const path = try std.fmt.allocPrint(a, "{s}/mutant-{d}-{d}-found.bin", .{ scratch, member.id, slot });
                        try quality.atomicWrite(a, path, raw);
                        break :found &.{path};
                    } else &.{};
                    if (try original.objection(mname, slot, e_outcome, &e_cap, found)) |why| {
                        row.outcome = @tagName(MutationOutcome.Inconclusive);
                        row.error_message = why;
                        inconclusive += 1;
                        row.duration_ms = elapsed(mstart);
                        try rows.append(a, row);
                        continue :mutants;
                    }
                    if (crash_kill) crashed += 1;
                    killed += 1;
                } else {
                    row.outcome = "Survived";
                    survived += 1;
                    if (first_survivor == null) first_survivor = mname;
                }
            } else {
                if (tried) {
                    row.outcome = "Survived";
                    survived += 1;
                    if (first_survivor == null) first_survivor = mname;
                } else {
                    row.outcome = @tagName(MutationOutcome.NotTried);
                    row.phase = "skipped";
                    row.error_message = "No example, saved input or search tried it";
                    not_tried += 1;
                }
                if (!host.instrumented) needs_fuzz_build_caveat = true;
            }
        }
        row.duration_ms = elapsed(mstart);
        try rows.append(a, row);
    }

    for (rows.items) |row| {
        if (row.witness_bytes) |raw| {
            try state.record(database, member.id, .fuzz_witness, raw);
            if (row.witness_text) |txt| if (row.witness_sha256) |sha| {
                const txt_json = try std.json.Stringify.valueAlloc(a, .{ .sha256 = sha, .shown_text = txt }, .{});
                try state.record(database, member.id, .fuzz_witness_text, txt_json);
            };
        }
        const res_json = try std.json.Stringify.valueAlloc(a, .{
            .slot = row.slot,
            .name = row.name,
            .outcome = row.outcome,
            .kill_kind = row.kill_kind,
            .primary_rule = row.primary_rule,
            .steps_checked = row.steps_checked,
            .duration_ms = row.duration_ms,
            .phase = row.phase,
            .witness_sha256 = row.witness_sha256,
            .witness_text = row.witness_text,
            .error_message = row.error_message,
        }, .{});
        try state.record(database, member.id, .mutant_result, res_json);
    }

    const score: ?f64 = if (mutant_count == 0 or untried(rows.items) > 0) null else @as(f64, @floatFromInt(killed)) * 100.0 / @as(f64, @floatFromInt(mutant_count));
    const sum_json = try std.json.Stringify.valueAlloc(a, .{
        .mode = "fuzz_mutants",
        .baseline_ok = true,
        .baseline_status = base_status_str,
        .baseline_duration_ms = base_stats.duration_ms,
        .total_mutants = mutant_count,
        .killed_mutants = killed,
        .survived_mutants = survived,
        .crashed_mutants = crashed,
        // As for those that the end of the suite left out: the recorded views
        // take the rows of the phase `skipped` from it.
        .errored_mutants = errored + not_tried,
        .mutation_score_pct = score,
        .seconds_per_mutant = seconds_per_mutant,
        .paired_target_name = paired_name,
    }, .{});
    try state.record(database, member.id, .mutant_summary, sum_json);

    if (needs_fuzz_build_caveat) {
        try state.record(database, member.id, .worker_note, try std.json.Stringify.valueAlloc(a, .{
            .severity = "caveat",
            .code = "fuzz_build_required_for_mutant_exploration",
            .trust_level = "caveat",
            .message = "Declared examples and harvested corpus only. Build with --fuzz to explore surviving fuzz mutants.",
        }, .{}));
    }
    if (mutant_count == 0) {
        const msg = "Mutant target declared zero mutants.";
        try state.record(database, member.id, .worker_note, try std.json.Stringify.valueAlloc(a, .{ .severity = "caveat", .code = "empty_mutant_inventory", .trust_level = "caveat", .message = msg }, .{}));
        return .{ .status = .inconclusive, .summary = msg };
    }
    if (original.failure) |message| {
        try state.record(database, member.id, .worker_note, try std.json.Stringify.valueAlloc(a, .{ .severity = "error", .code = reasons.original_fails, .trust_level = "full", .message = message }, .{}));
        return .{ .status = .finding, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed (the original fails too)", .{ killed, mutant_count }) };
    }
    if (errored > 0) {
        return .{ .status = .@"error", .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed ({s})", .{ killed, mutant_count, try missing(a, rows.items, errored) }), .stopped_by = mutantStop(rows.items, errored) };
    }
    if (survived > 0) {
        return .{ .status = .finding, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed ({d} survived, first {s})", .{ killed, mutant_count, survived, first_survivor.? }) };
    }
    if (not_tried == mutant_count) return .{ .status = .nothing_to_check, .summary = "No example or saved input tried its mutants; add an example, or build with `--fuzz` to search for one" };
    if (not_tried > 0) {
        return .{ .status = .inconclusive, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed ({d} not tried)", .{ killed, mutant_count, not_tried }) };
    }
    if (inconclusive > 0) {
        return .{ .status = .inconclusive, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed ({d} inconclusive)", .{ killed, mutant_count, inconclusive }) };
    }
    return .{ .status = .verified, .summary = try std.fmt.allocPrint(a, "{d}/{d} mutants killed (100.0%)", .{ killed, mutant_count }) };
}

fn runMember(a: Allocator, exe: []const u8, scratch: []const u8, member: Member, database: *db.Database, options: Options, started: u64, host: Host) !Result {
    const io = profile.io();
    const instrumented = host.instrumented;
    // A mutants member grades many workers. Its `Result` keeps the default reason.
    if (member.kind == .model_mutants) return runModelMutants(a, io, exe, scratch, member, database, options, started, host);
    if (member.kind == .fuzz_mutants) return runFuzzMutants(a, io, exe, scratch, member, database, options, started, host);

    const selector = try std.fmt.allocPrint(a, "--target={s}", .{member.name});
    const report_dir = try std.fmt.allocPrint(a, "{s}/{d}", .{ scratch, member.id });
    const corpus = try std.fmt.allocPrint(a, "{s}/corpus-{s}", .{ scratch, std.fmt.bytesToHex(&hash(member.name), .lower) });
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ exe, "__suite_worker" });
    var model_health_map: ?quality.HealthMapping = null;
    defer if (model_health_map) |m| m.unmap();

    switch (member.kind) {
        .solve => try args.appendSlice(a, &.{ "__suite_verify", selector }),
        .model_explore => {
            const health_path = try std.fmt.allocPrint(a, "{s}/model-health-{d}.shared", .{ scratch, member.id });
            model_health_map = try quality.createHealth(a, health_path);
            try args.appendSlice(a, &.{ "__suite_verify", selector, try std.fmt.allocPrint(a, "--health={s}", .{health_path}) });
        },
        .model_mutants, .fuzz_mutants => unreachable,
        .fuzz => {
            // A trace target's input is a recording: there is no campaign for it.
            const campaign = instrumented and !member.recorded;
            try args.appendSlice(a, &.{ if (campaign) "run" else "check", selector, "--detailed", try std.fmt.allocPrint(a, "--report-dir={s}", .{report_dir}) });
            if (campaign) {
                try args.appendSlice(a, &.{ corpus, try std.fmt.allocPrint(a, "--time={s}", .{options.seconds}), try std.fmt.allocPrint(a, "--worst-dir={s}/worst", .{report_dir}) });
                if (options.shrink_findings) try args.append(a, "--suite-shrink");
                try args.appendSlice(a, options.fuzz_options[0..options.fuzz_option_count]);
            } else if (!member.recorded) for (options.fuzz_options[0..options.fuzz_option_count]) |option| {
                // Without a campaign the examples still have their limits, and
                // a growth limit that nothing can judge is reported as such.
                if (limitsOneInput(option) or std.mem.startsWith(u8, option, "--max-growth=")) try args.append(a, option);
            };
            if (member.recorded) {
                try database.run("INSERT INTO notes(target_id,severity,code,message) VALUES (?1,'info','trace_target','A trace target: a suite checks its declared recordings. Its input is a recording of a run, so it is not fuzzed or profiled.')", .{member.id});
            } else if (!instrumented) {
                try database.run("INSERT INTO notes(target_id,severity,code,message) VALUES (?1,'caveat','fuzz_build_required','Declared examples and baseline only. Build with --fuzz to explore new inputs.')", .{member.id});
                try database.run("UPDATE targets SET trust_level='caveat' WHERE target_id=?", .{member.id});
            }
        },
        .profile => {
            try args.appendSlice(a, &.{ "profile", selector, try std.fmt.allocPrint(a, "--output={s}", .{report_dir}) });
            if (options.probe) |probe| {
                try args.append(a, "--probe-inputs-only");
                try args.append(a, try stageProbeInputs(a, io, database.*, member, report_dir, probe.witnesses));
            } else {
                if (std.Io.Dir.cwd().access(io, corpus, .{})) |_| try args.append(a, corpus) else |_| {}
                if (try stageWorstWitnesses(a, io, database.*, member, report_dir)) |paths| try args.append(a, paths);
            }
            try args.appendSlice(a, options.source_dirs[0..options.source_count]);
            if (options.memoryLimit()) |limit| try args.append(a, limit);
        },
        .bench_workload, .bench_scenario => {
            try args.appendSlice(a, &.{ "bench", selector, try std.fmt.allocPrint(a, "--output={s}", .{report_dir}) });
            try args.appendSlice(a, options.source_dirs[0..options.source_count]);
            if (options.memoryLimit()) |limit| try args.append(a, limit);
            if (options.sentinel) try args.append(a, "--drift-sentinel");
            // Recording stacks can take longer than the runs. It must not use
            // up the time that the measurements need.
            if (options.timeout) |timeout| try args.append(a, try std.fmt.allocPrint(a, "--profile-time={d}", .{@as(f64, @floatFromInt(timeout)) / 2000}));
            if (options.probe) |probe| if (probe.sizes) |sizes| {
                try args.append(a, try std.fmt.allocPrint(a, "--sizes={s}", .{sizes}));
            };
        },
    }
    const log_path = try std.fmt.allocPrintSentinel(a, "{s}/worker-{d}.log", .{ scratch, member.id }, 0);
    var sink: IngestSink = .{ .a = a, .database = database, .target_id = member.id, .state = .{ .probe_seq = if (options.probe) |p| p.seq else 0 } };
    defer sink.state.deinit();

    const stats = try spawnStreamWorker(a, io, args.items, log_path, started, options.timeout, options.probe == null, &sink, IngestSink.onFrame);
    if (stats.record_error) |msg| return .{ .status = .@"error", .summary = try std.fmt.allocPrint(a, "{s} ({s})", .{ msg, database.message() }), .reason = .record_error };
    if (stats.stopped) |message| return .{ .status = .@"error", .summary = message, .reason = if (stats.timed_out) .deadline else .interrupted };

    const bits: u32 = @bitCast(stats.status_bits);
    const cause = stats.cause();
    if (member.kind == .model_explore and !sink.saw_model_runs and cause == .target) {
        if (model_health_map) |m| {
            if (try synthesizeModelCrash(a, database, &sink.state, member.id, m.health)) |crash_summary| {
                const crashed = "[roc crashed] ";
                const said = stats.diagnostic orelse "";
                const why = if (std.mem.startsWith(u8, said, crashed)) try std.fmt.allocPrint(a, "{s}: {s}", .{ crash_summary, said[crashed.len..] }) else crash_summary;
                return .{ .status = .finding, .summary = why, .reason = .model_crash };
            }
        }
    }
    const killed = "Something outside stopped the worker before it ended, so its checks are not done";
    if (signaled(bits)) {
        if (cause == .outside) return .{ .status = .@"error", .summary = killed, .reason = .signaled, .stopped_by = .signal };
        return .{ .status = .@"error", .summary = stats.diagnostic orelse if (native.windows) try std.fmt.allocPrint(a, "Worker terminated with Windows exception 0x{X:0>8}", .{bits}) else try std.fmt.allocPrint(a, "Worker terminated by {s}", .{@tagName(std.c.W.TERMSIG(bits))}), .reason = .signaled };
    }
    if (stats.truncated_frame) return .{ .status = .@"error", .summary = "Worker ended during a telemetry frame", .reason = .truncated_frame };
    if (!exited(bits)) return .{ .status = .@"error", .summary = "Worker did not report an exit status", .reason = .no_exit_status };
    const code = exitStatus(bits);
    if (sink.state.verdict) |verdict| {
        // A worker's exit status repeats its verdict. One that says it passed
        // and then fails, or reports a finding and exits cleanly, broke its
        // protocol, and neither statement is trusted.
        if (verdictExit(verdict)) |expected| if (code != expected) {
            return .{ .status = .@"error", .summary = try std.fmt.allocPrint(a, "Worker sent verdict {d} and exited with status {d}", .{ verdict, code }), .reason = .verdict_exit_mismatch };
        };
        // An inconclusive trace target says why in its report, whose line
        // is the member's summary already.
        const summary = if (member.recorded and verdict == 1) null else if (member.kind == .profile and verdict == 6) profile.no_input else stats.diagnostic;
        return .{ .status = switch (verdict) {
            0 => .verified,
            1 => .inconclusive,
            2 => .finding,
            4 => .passed_bounded,
            5 => .improved,
            6 => .nothing_to_check,
            else => .@"error",
        }, .summary = summary, .reason = .verdict };
    }
    // Silence is not a pass from a worker whose kind concludes with a verdict.
    if (code == 0 and member.kind.sendsVerdict()) {
        return .{ .status = .@"error", .summary = "Worker exited with status 0 and sent no verdict", .reason = .no_verdict };
    }
    if (cause == .outside) return .{ .status = .@"error", .summary = killed, .reason = .exit_code, .stopped_by = .signal };
    return .{ .status = switch (code) {
        0 => .verified,
        1 => if (cause == .target) .finding else .@"error",
        else => .@"error",
    }, .summary = stats.diagnostic orelse if (code == 0) null else try std.fmt.allocPrint(a, "Worker exited with status {d} and did not say why", .{code}), .reason = .exit_code };
}

const Diagnostic = struct { text: []const u8, named: bool };

fn workerDiagnostic(a: Allocator, io: std.Io, path: []const u8, fd: c_int) ?Diagnostic {
    const length = (std.Io.Dir.cwd().statFile(io, path, .{}) catch return null).size;
    var buffer: [16 * 1024]u8 = undefined;
    const offset = length -| buffer.len;
    const n = native.pread(fd, &buffer, @min(length, buffer.len), @intCast(offset));
    if (n <= 0) return null;
    var lines = std.mem.splitScalar(u8, buffer[0..@intCast(n)], '\n');
    var fallback: ?[]const u8 = null;
    var finding: ?[]const u8 = null;
    var refusal: ?[]const u8 = null;
    var told: ?[]const u8 = null;
    while (lines.next()) |raw| {
        // An indented line is the program's own text.
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (line.len == 0 or line.len > 1024 or !std.unicode.utf8ValidateSlice(line)) continue;
        fallback = line;
        if (std.mem.startsWith(u8, line, verdicts.worker_mark)) told = line[verdicts.worker_mark.len..];
        if (std.mem.startsWith(u8, line, "roc-star: ")) refusal = line;
        for ([_][]const u8{ "[roc crashed]", "[roc expect failed]", "[roc-star leak]", "[roc-star budget exceeded]", "[roc-star trace violation]", "[roc-star crash probe]", quality.time_limit.mark, quality.time_limit.held_mark, "roc-star profile:", "roc-star bench:" }) |prefix| {
            if (std.mem.startsWith(u8, line, prefix)) finding = line;
        }
    }
    const text = a.dupe(u8, told orelse finding orelse refusal orelse fallback orelse return null) catch return null;
    // A crash probe or a limit that is told of on the way is no end.
    const named = if (told != null) true else if (finding) |line| for ([_][]const u8{ "[roc-star crash probe]", quality.time_limit.held_mark }) |mark| {
        if (std.mem.startsWith(u8, line, mark)) break false;
    } else true else false;
    return .{ .text = text, .named = named };
}

fn probeHostCount() u64 {
    return 0;
}

fn probeHostName(_: Allocator, _: u64) []const u8 {
    return "";
}

fn probeHostKind(_: u64) Kind {
    return .bench_workload;
}

const probe_host: Host = .{
    .count = &probeHostCount,
    .name = &probeHostName,
    .kind = &probeHostKind,
    .instrumented = false,
};

pub fn probeCli(argc: usize, argv: [*][*:0]u8) noreturn {
    const exe = if (argc > 0) std.mem.span(argv[0]) else "TARGET";
    const code = probeRun(argc, argv) catch |err| failCmd("suite", exe, err);
    std.c._exit(code);
}

fn probeRun(argc: usize, argv: [*][*:0]u8) !u8 {
    if (argc < 6 or argc > 70) return error.InvalidProbeRequest;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = std.mem.span(argv[2]);
    const id = try std.fmt.parseInt(i64, std.mem.span(argv[3]), 10);
    const seq = try std.fmt.parseInt(i64, std.mem.span(argv[4]), 10);
    if (id < 1 or seq < 1) return error.InvalidProbeRequest;
    try quality.supervision.beginSupervising();
    var database = try db.Database.openProbeWriter(path);
    defer database.close();
    // No statement survives across measurement or final checkpoint.
    const member: Member = blk: {
        const stmt = try database.prepare("SELECT name,kind FROM targets WHERE target_id=?");
        defer stmt.finalize();
        try stmt.bindInt(1, id);
        if (try stmt.step() != .row) return error.UnknownProbeTarget;
        const name = try a.dupe(u8, stmt.column(0).text);
        const kind = std.meta.stringToEnum(Kind, stmt.column(1).text) orelse return error.InvalidProbeTarget;
        break :blk .{ .id = id, .name = name, .kind = kind };
    };
    const scratch = std.mem.span(argv[5]);
    var probe: Probe = .{ .seq = seq };
    switch (member.kind) {
        .bench_workload => if (argc == 7) {
            probe.sizes = std.mem.span(argv[6]);
        } else if (argc != 6) return error.InvalidProbeSizes,
        .bench_scenario => if (argc != 6) return error.InvalidProbeSizes,
        .profile => {
            if (argc == 6) return error.MissingProbeWitnesses;
            const ids = try a.alloc(i64, argc - 6);
            for (ids, 6..) |*witness, i| witness.* = try std.fmt.parseInt(i64, std.mem.span(argv[i]), 10);
            probe.witnesses = ids;
        },
        else => return error.InvalidProbeTarget,
    }
    try database.run("INSERT INTO probes(probe_id,target_id,status,started_at_utc) VALUES (?,?,'running',strftime('%Y-%m-%dT%H:%M:%fZ','now'))", .{ seq, id });
    const result = runMember(a, std.mem.span(argv[0]), scratch, member, &database, .{ .probe = probe }, profile.nowNs(), probe_host) catch |err|
        Result{ .status = .@"error", .summary = @errorName(err) };
    try database.run("UPDATE probes SET status=?,summary=?,finished_at_utc=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE probe_id=?", .{ @tagName(result.status), result.summary, seq });
    try finishDatabase(database);
    return result.status.exitCode();
}

fn stageProbeInputs(a: Allocator, io: std.Io, database: db.Database, member: Member, report_dir: []const u8, witnesses: []const i64) ![]const u8 {
    if (witnesses.len == 0) return error.MissingProbeWitnesses;
    const stmt = try database.prepare(
        \\SELECT w.raw_bytes FROM witnesses w WHERE witness_id=?1 AND EXISTS (
        \\ SELECT 1 FROM profile_inputs p WHERE p.target_id=?2 AND p.witness_id=w.witness_id
        \\)
    );
    defer stmt.finalize();
    const folder = try std.fs.path.join(a, &.{ report_dir, "selected-witnesses" });
    try std.Io.Dir.cwd().createDirPath(io, folder);
    for (witnesses) |id| {
        try stmt.bindInt(1, id);
        try stmt.bindInt(2, member.id);
        if (try stmt.step() != .row) return error.UnknownProbeWitness;
        const path = try std.fmt.allocPrint(a, "{s}/{d}.bin", .{ folder, id });
        try quality.atomicWrite(a, path, stmt.column(0).blob);
        try stmt.reset();
    }
    return folder;
}

fn stageWorstWitnesses(a: Allocator, io: std.Io, database: db.Database, member: Member, report_dir: []const u8) !?[]const u8 {
    const query = try database.prepare(
        \\SELECT DISTINCT w.witness_id, w.raw_bytes FROM fuzz_worst_frontier f
        \\JOIN targets t USING(target_id) JOIN witnesses w USING(witness_id)
        \\WHERE t.kind='fuzz' AND t.name=? ORDER BY w.witness_id
    );
    defer query.finalize();
    try query.bindText(1, member.name);
    const folder = try std.fs.path.join(a, &.{ report_dir, "worst-witnesses" });
    var present = false;
    while (try query.step() == .row) {
        if (!present) try std.Io.Dir.cwd().createDirPath(io, folder);
        present = true;
        const id = query.column(0).integer;
        const path = try std.fmt.allocPrint(a, "{s}/{d}.bin", .{ folder, id });
        try quality.atomicWrite(a, path, query.column(1).blob);
    }
    return if (present) folder else null;
}

fn hash(bytes: []const u8) [32]u8 {
    var result: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}

pub fn serveSaved(argc: usize, argv: [*][*:0]u8, live: bool) noreturn {
    const exe_hint = if (argc > 0) std.mem.span(argv[0]) else "TARGET";
    if (argc == 3 and (std.mem.eql(u8, std.mem.span(argv[2]), "--help") or std.mem.eql(u8, std.mem.span(argv[2]), "-h"))) {
        profile.print("TARGET serve RESULTS.sqlite [--port=N] [--no-open]\n", .{});
        std.c._exit(0);
    }
    if (argc < 3) failCmd("serve", exe_hint, error.ExpectedDatabasePath);
    var options: serve.Options = .{};
    for (3..argc) |i| {
        const arg = std.mem.span(argv[i]);
        if (optionValue(arg, "--port=")) |port| {
            options.port = std.fmt.parseInt(u16, port, 10) catch failCmd("serve", exe_hint, error.InvalidPort);
        } else if (std.mem.eql(u8, arg, "--no-open")) {
            options.open_browser = false;
        } else failCmd("serve", exe_hint, error.UnknownServeOption);
    }
    if (live) {
        quality.supervision.beginSupervising() catch |err| failCmd("serve", exe_hint, err);
        const exe = std.process.executablePathAlloc(profile.io(), std.heap.c_allocator) catch failCmd("serve", exe_hint, error.CannotLocateSuiteExecutable);
        serve.runLiveSuite(std.mem.span(argv[2]), exe, options);
    }
    serve.runSuite(std.mem.span(argv[2]), options);
}

pub const ReportFormat = enum { md, json };

pub const ReportOptions = struct {
    command: []const u8 = "report",
    format: ReportFormat = .md,
    target: ?[]const u8 = null,
};

const SavedReportCliOptions = struct {
    path: ?[:0]const u8 = null,
    format: ReportFormat = .md,
    target: ?[]const u8 = null,
    against: ?[]const u8 = null,
    fail_on: bool = false,
    fail_on_loss: bool = false,
    help: bool = false,
};

fn parseReport(argc: usize, argv: [*][*:0]u8) !SavedReportCliOptions {
    var result: SavedReportCliOptions = .{};
    for (2..argc) |i| {
        const arg = std.mem.span(argv[i]);
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            result.help = true;
            return result;
        } else if (optionValue(arg, "--format=")) |value| {
            if (std.mem.eql(u8, value, "md")) {
                result.format = .md;
            } else if (std.mem.eql(u8, value, "json")) {
                result.format = .json;
            } else return error.InvalidReportFormat;
        } else if (optionValue(arg, "--target=")) |value| {
            if (value.len == 0 or result.target != null) return error.InvalidTarget;
            result.target = value;
        } else if (optionValue(arg, "--db=")) |value| {
            if (value.len == 0 or result.path != null) return error.EmptyDatabasePath;
            result.path = value;
        } else if (optionValue(arg, "--against=")) |value| {
            if (value.len == 0 or result.against != null) return error.EmptyDatabasePath;
            result.against = value;
        } else if (optionValue(arg, "--fail-on=")) |value| {
            result.fail_on_loss = std.mem.eql(u8, value, "loss");
            if (!result.fail_on_loss and !std.mem.eql(u8, value, "none")) return error.InvalidFailOn;
            result.fail_on = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownReportOption;
        } else {
            if (result.path != null) return error.UnexpectedReportArgument;
            result.path = arg;
        }
    }
    if (!result.help and result.path == null) return error.ExpectedDatabasePath;
    if (result.fail_on and result.against == null) return error.FailOnWithoutAgainst;
    return result;
}

pub fn reportSaved(argc: usize, argv: [*][*:0]u8) noreturn {
    const exe = if (argc > 0) std.mem.span(argv[0]) else "TARGET";
    const opts = parseReport(argc, argv) catch |err| failCmd("report", exe, err);
    if (opts.help) {
        profile.print(
            \\TARGET report RESULTS.sqlite [--agent] [--format=json|md] [--target=NAME]
            \\TARGET report NEW.sqlite --against=OLD.sqlite [--fail-on=none|loss] [--format=json|md] [--target=NAME]
            \\
            \\Render a saved suite SQLite database (roc-star-db/1 or roc-star-db/2) for an agent or script.
            \\--agent outputs compact Markdown (default; also ROC_STAR_AGENT=1).
            \\--format=json emits structured JSON instead of Markdown.
            \\--target=NAME narrows the report to one suite target.
            \\
            \\--against=OLD lists what NEW no longer checks, or checks less, than the
            \\earlier recording OLD, and what it checks in addition.
            \\--fail-on=loss exits 1 if NEW checks less, or did not check a target that
            \\OLD checked. By default (none) the comparison only informs, and exits 0.
            \\
        , .{});
        std.c._exit(0);
    }
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ro = db.Database.openReadOnly(opts.path.?) catch |err| failCmd("report", exe, err);
    defer ro.close();
    if (opts.against) |path| {
        const earlier = a.dupeSentinel(u8, path, 0) catch |err| failCmd("report", exe, err);
        var old = db.Database.openReadOnly(earlier) catch |err| {
            writeAllFd(2, "roc-star report: cannot open the recording that --against names\n");
            failCmd("report", exe, err);
        };
        defer old.close();
        const result = suite_compare.compare(a, ro, opts.path.?, old, path, exe, .{
            .json = opts.format == .json,
            .target = opts.target,
            .fail_on_loss = opts.fail_on_loss,
        }) catch |err| failCmd("report", exe, err);
        writeAllFd(1, result.text);
        std.c._exit(result.exit);
    }
    const text = renderSuiteReport(a, ro, opts.path.?, exe, .{
        .command = "report",
        .format = opts.format,
        .target = opts.target,
    }) catch |err| failCmd("report", exe, err);
    writeAllFd(1, text);
    std.c._exit(0);
}

const SchemaCaps = struct {
    has_worker_notes: bool = false,
    has_mutant_summaries: bool = false,
    has_mutant_results: bool = false,
    has_assurance_view: bool = false,
    model_has_cycle_start: bool = false,
    model_has_bounded_reason: bool = false,
    model_has_k_bound: bool = false,
    model_has_actions_checked: bool = false,
    model_has_por_mode: bool = false,
    model_has_por_disabled_reason: bool = false,
    model_has_dedup_mode: bool = false,
    targets_have_stopped_by: bool = false,
    solve_has_certified: bool = false,
    solve_has_certify_requested: bool = false,
    solve_has_proof_steps: bool = false,
    solve_has_unsat_core: bool = false,
    solve_has_dropped_hypotheses: bool = false,
    solve_has_vacuous: bool = false,
    solve_has_vacuity_status: bool = false,
    solve_has_necessity_status: bool = false,
    solve_has_expect_mode: bool = false,
    solve_has_diagnostic: bool = false,
};

pub fn detectSchema(database: db.Database) !SchemaCaps {
    var caps: SchemaCaps = .{ .targets_have_stopped_by = try recorded_commands.hasColumn(database, "targets", "stopped_by") };
    {
        const stmt = try database.prepare(
            "SELECT type, name FROM sqlite_master WHERE (type='table' AND name IN ('worker_notes','mutant_summaries','mutant_results')) OR (type='view' AND name='v_assurance_summary')",
        );
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            if (stmt.column(1) == .text) {
                const name = stmt.column(1).text;
                if (std.mem.eql(u8, name, "worker_notes")) caps.has_worker_notes = true;
                if (std.mem.eql(u8, name, "mutant_summaries")) caps.has_mutant_summaries = true;
                if (std.mem.eql(u8, name, "mutant_results")) caps.has_mutant_results = true;
                if (std.mem.eql(u8, name, "v_assurance_summary")) caps.has_assurance_view = true;
            }
        }
    }
    {
        const stmt = try database.prepare("PRAGMA table_info(model_runs)");
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            if (stmt.column(1) == .text) {
                const col = stmt.column(1).text;
                if (std.mem.eql(u8, col, "cycle_start_step")) caps.model_has_cycle_start = true;
                if (std.mem.eql(u8, col, "bounded_reason")) caps.model_has_bounded_reason = true;
                if (std.mem.eql(u8, col, "k_bound")) caps.model_has_k_bound = true;
                if (std.mem.eql(u8, col, "actions_checked")) caps.model_has_actions_checked = true;
                if (std.mem.eql(u8, col, "por_mode")) caps.model_has_por_mode = true;
                if (std.mem.eql(u8, col, "por_disabled_reason")) caps.model_has_por_disabled_reason = true;
                if (std.mem.eql(u8, col, "dedup_mode")) caps.model_has_dedup_mode = true;
            }
        }
    }
    {
        const stmt = try database.prepare("PRAGMA table_info(solve_claims)");
        defer stmt.finalize();
        while (try stmt.step() == .row) {
            if (stmt.column(1) == .text) {
                const col = stmt.column(1).text;
                if (std.mem.eql(u8, col, "certified")) caps.solve_has_certified = true;
                if (std.mem.eql(u8, col, "certify_requested")) caps.solve_has_certify_requested = true;
                if (std.mem.eql(u8, col, "proof_steps")) caps.solve_has_proof_steps = true;
                if (std.mem.eql(u8, col, "unsat_core_json")) caps.solve_has_unsat_core = true;
                if (std.mem.eql(u8, col, "dropped_hypotheses_json")) caps.solve_has_dropped_hypotheses = true;
                if (std.mem.eql(u8, col, "vacuous")) caps.solve_has_vacuous = true;
                if (std.mem.eql(u8, col, "vacuity_status")) caps.solve_has_vacuity_status = true;
                if (std.mem.eql(u8, col, "necessity_status")) caps.solve_has_necessity_status = true;
                if (std.mem.eql(u8, col, "expect_mode")) caps.solve_has_expect_mode = true;
                if (std.mem.eql(u8, col, "diagnostic_json")) caps.solve_has_diagnostic = true;
            }
        }
    }
    return caps;
}

fn colStr(a: Allocator, stmt: db.Statement, idx: usize) !?[]const u8 {
    return switch (stmt.column(idx)) {
        .text => |s| try a.dupe(u8, s),
        else => null,
    };
}

pub fn colStrAny(a: Allocator, stmt: db.Statement, idx: usize) !?[]const u8 {
    return switch (stmt.column(idx)) {
        .text => |s| try a.dupe(u8, s),
        .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        .real => |r| try std.fmt.allocPrint(a, "{d}", .{r}),
        else => null,
    };
}

fn colInt(stmt: db.Statement, idx: usize) ?i64 {
    return switch (stmt.column(idx)) {
        .integer => |n| n,
        .real => |r| @intFromFloat(r),
        .text => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn colReal(stmt: db.Statement, idx: usize) ?f64 {
    return switch (stmt.column(idx)) {
        .real => |r| r,
        .integer => |n| @floatFromInt(n),
        .text => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

const RunMetaRow = struct {
    schema_version: []const u8,
    status: []const u8,
    command: []const u8,
    executable: ?[]const u8,
    instrumented: bool,
    headline_metric: []const u8,
    counter_backend: []const u8,
};

const NoteRow = struct {
    severity: []const u8,
    code: []const u8,
    trust_level: []const u8,
    message: []const u8,
    details_json: ?[]const u8 = null,
};

const ModelRuleRow = struct {
    name: []const u8,
    rule_kind: []const u8,
    verdict: []const u8,
    hit_count: ?i64,
    blamed: bool,
};

const ModelTraceStepRow = struct {
    trace_id: i64,
    trace_purpose: []const u8,
    rule_name: []const u8,
    step_idx: i64,
    event_name: ?[]const u8,
    state_before_json: []const u8,
    state_after_json: []const u8,
    diff_json: []const u8,
};

const ModelRunRow = struct {
    mode: []const u8,
    verdict: []const u8,
    extent: ?[]const u8,
    depth_limit: ?[]const u8,
    max_depth_reached: ?i64,
    total_states: ?i64,
    total_steps: ?i64,
    verify_mode: ?[]const u8 = null,
    outside_rejects: ?i64,
    cycle_start_step: ?i64,
    bounded_reason: ?[]const u8,
    k_bound: ?i64,
    actions_checked: ?i64,
    por_mode: ?[]const u8 = null,
    por_disabled_reason: ?[]const u8,
    dedup_mode: ?[]const u8,
};

const BlastOpRow = struct {
    op_name: []const u8,
    width_bits: i64,
    op_count: i64,
    clauses_added: i64,
};

const EvalFaultRow = struct {
    node_id: i64,
    label: []const u8,
    op_name: []const u8,
    width_bits: ?i64,
    value_u64: ?[]const u8,
    signed_i64: ?i64,
    defined: bool,
    claim_holds: ?i64,
};

const SolveVarRow = struct {
    name: []const u8,
    sort: []const u8,
    width_bits: i64,
    value_u64: ?[]const u8,
    signed_i64: ?i64,
    boundary_tag: ?[]const u8,
};

const SolveClaimRow = struct {
    claim_id: i64,
    name: []const u8,
    query_kind: []const u8,
    verdict: []const u8,
    wall_ns: ?i64,
    clauses: ?i64,
    conflicts: ?i64,
    conflict_budget: []const u8,
    decisions: ?i64,
    propagations: ?i64,
    assumptions_json: ?[]const u8,
    error_message: ?[]const u8,
    certified: bool,
    certify_requested: bool = false,
    proof_steps: ?i64,
    unsat_core_json: ?[]const u8,
    dropped_hypotheses_json: ?[]const u8,
    vacuous: bool,
    vacuity_status: ?[]const u8 = null,
    necessity_status: ?[]const u8 = null,
    expect_mode: ?[]const u8,
    diagnostic_json: ?[]const u8,
    blast_ops: []const BlastOpRow,
    fault_nodes: []const EvalFaultRow,
    variables: []const SolveVarRow,
};

const FuzzTickRow = struct {
    elapsed_ms: i64,
    attempted: i64,
    accepted: i64,
    decode_rejected: i64,
    property_rejected: i64,
    cov_edges: ?i64,
    goals_reached: i64,
    exec_per_sec: ?f64,
};

const FuzzFindingRow = struct {
    finding_kind: []const u8,
    message: []const u8,
    original_bytes: i64,
    minimized_bytes: ?i64,
    breadcrumbs_json: ?[]const u8,
    trace_complete: bool,
    dropped_trace_events: i64,
    witness_sha256: ?[]const u8,
    witness_shown: ?[]const u8,
};

const FuzzExampleFailRow = struct {
    name: []const u8,
    outcome: []const u8,
    finding_kind: ?[]const u8,
    trace_rules_passed: ?i64,
};

const FuzzTraceRuleRow = struct {
    scope_kind: []const u8,
    region_name: []const u8,
    rule_kind: []const u8,
    arg_a: []const u8,
    arg_b: ?[]const u8,
    expected_count: ?i64,
    observed_a: i64,
    observed_b: i64,
};

const MutantSummaryRow = struct {
    mode: []const u8,
    baseline_ok: bool,
    baseline_status: ?[]const u8,
    total_mutants: i64,
    killed_mutants: i64,
    survived_mutants: i64,
    crashed_mutants: i64,
    errored_mutants: i64,
    mutation_score_pct: ?f64,
    paired_target_name: ?[]const u8,
};

const MutantItemRow = struct {
    slot: i64,
    name: []const u8,
    outcome: []const u8,
    kill_kind: ?[]const u8,
    primary_rule: ?[]const u8,
    phase: ?[]const u8,
    witness_text: ?[]const u8,
    error_message: ?[]const u8,
};

const BenchCaseFailRow = struct {
    label: []const u8,
    failed_stage: []const u8,
    failed_reason: ?[]const u8,
};

const BenchFitRow = struct {
    axis_name: []const u8,
    metric: []const u8,
    points: i64,
    exponent: ?f64,
    r2: ?f64,
    class: []const u8,
    unsettled_reason: ?[]const u8,
    /// Null too in a recording older than the column.
    growth_ruled_out: ?f64,
    max_growth_declared: ?[]const u8,
    max_growth_over: bool,
};

const AssuranceRow = struct {
    claim_count: i64 = 0,
    certifiable_claims: i64 = 0,
    certified_claims: i64 = 0,
    certify_requested_claims: i64 = 0,
    vacuity_checked_claims: i64 = 0,
    vacuity_ignored_claims: i64 = 0,
    necessity_checked_claims: i64 = 0,
    necessity_skipped_claims: usize = 0,
    vacuity_incomplete_claims: usize = 0,
    vacuous_claims: usize = 0,
    disabled_claims: usize = 0,
    redundant_hypotheses_claims: i64 = 0,
    max_budget_pct: ?f64 = null,
    model_mode: ?[]const u8 = null,
    model_extent: ?[]const u8 = null,
    bounded_reason: ?[]const u8 = null,
    dedup_mode: ?[]const u8 = null,
    por_mode: ?[]const u8 = null,
    por_disabled_reason: ?[]const u8 = null,
    verify_mode: ?[]const u8 = null,
    total_states: ?i64 = null,
    goals_reached: ?i64 = null,
    goals_total: ?i64 = null,
    dead_events: ?i64 = null,
    fuzz_attempted: ?i64 = null,
    fuzz_accepted: ?i64 = null,
    fuzz_accepted_pct: ?f64 = null,
    fuzz_decode_rejected: ?i64 = null,
    fuzz_property_rejected: ?i64 = null,
    fuzz_goals_reached: ?i64 = null,
    fuzz_goals_total: ?i64 = null,
    fuzz_examples_total: ?i64 = null,
    fuzz_retained_witnesses: ?i64 = null,
    fuzz_trace_rules_passed: ?i64 = null,
    fuzz_trace_rules_total: ?i64 = null,
    total_mutants: ?i64 = null,
    killed_mutants: ?i64 = null,
    survived_mutants: ?i64 = null,
    mutation_score_pct: ?f64 = null,
    paired_target_id: ?i64 = null,
    paired_fuzz_id: ?i64 = null,
    paired_fuzz_name: ?[]const u8 = null,
    paired_fuzz_status: ?[]const u8 = null,
    paired_mutants_id: ?i64 = null,
    paired_mutation_score_pct: ?f64 = null,
    paired_symbolic_id: ?i64 = null,
    paired_spec_id: ?i64 = null,
    evidence_summary: ?[]const u8 = null,
};

const TargetReportData = struct {
    target_id: i64,
    seq_order: i64,
    name: []const u8,
    kind: []const u8,
    module_hint: ?[]const u8,
    status: []const u8,
    /// What ended it from outside, or null.
    stopped_by: ?[]const u8 = null,
    trust_level: []const u8,
    summary_line: ?[]const u8,
    duration_ms: ?i64,
    validity_json: ?[]const u8,
    machine_busy: bool = false,
    sentinel_drift: ?f64 = null,
    assurance: ?AssuranceRow = null,

    notes: []const NoteRow = &.{},
    model_run: ?ModelRunRow = null,
    model_rules: []const ModelRuleRow = &.{},
    dead_events: []const []const u8 = &.{},
    model_trace_steps: []const ModelTraceStepRow = &.{},
    solve_claims: []const SolveClaimRow = &.{},
    fuzz_tick: ?FuzzTickRow = null,
    fuzz_unreached_goals: []const []const u8 = &.{},
    fuzz_findings: []const FuzzFindingRow = &.{},
    fuzz_failed_examples: []const FuzzExampleFailRow = &.{},
    fuzz_failed_trace_rules: []const FuzzTraceRuleRow = &.{},
    mutant_summary: ?MutantSummaryRow = null,
    mutant_results: []const MutantItemRow = &.{},
    bench_failed_cases: []const BenchCaseFailRow = &.{},
    bench_fits: []const BenchFitRow = &.{},

    priority: u8 = 5,
    repair_class: []const u8 = "code_defect",
    failure_mode: []const u8 = "ok",
    caveat_codes: []const []const u8 = &.{},
};

fn loadTargetData(a: Allocator, database: db.Database, caps: SchemaCaps, stmt_row: db.Statement) !TargetReportData {
    const tid = colInt(stmt_row, 0) orelse return error.CorruptSuiteDatabase;
    var t: TargetReportData = .{
        .target_id = tid,
        .seq_order = colInt(stmt_row, 1) orelse 0,
        .name = (try colStr(a, stmt_row, 2)) orelse "",
        .kind = (try colStr(a, stmt_row, 3)) orelse "",
        .module_hint = try colStr(a, stmt_row, 4),
        .status = (try colStr(a, stmt_row, 5)) orelse "pending",
        .trust_level = (try colStr(a, stmt_row, 6)) orelse "full",
        .summary_line = try colStr(a, stmt_row, 7),
        .duration_ms = colInt(stmt_row, 8),
        .validity_json = try colStr(a, stmt_row, 9),
    };

    t.stopped_by = try stoppedBy(a, database, caps, tid, t.status, t.summary_line);

    if (t.validity_json) |vj| {
        if (std.json.parseFromSliceLeaky(std.json.Value, a, vj, .{ .allocate = .alloc_if_needed })) |val| {
            if (val == .object) {
                if (val.object.get("machine_busy")) |mb| {
                    t.machine_busy = (mb == .bool and mb.bool) or (mb == .integer and mb.integer != 0);
                }
                if (val.object.get("sentinel_drift")) |sd| {
                    t.sentinel_drift = switch (sd) {
                        .float => |f| f,
                        .integer => |i| @floatFromInt(i),
                        else => null,
                    };
                }
            }
        } else |_| {}
    }

    var notes_list: std.ArrayList(NoteRow) = .empty;
    if (caps.has_worker_notes) {
        const wq = try database.prepare("SELECT severity,code,trust_level,message,details_json FROM worker_notes WHERE target_id=?1 ORDER BY note_id");
        defer wq.finalize();
        try wq.bindInt(1, tid);
        while (try wq.step() == .row) {
            try notes_list.append(a, .{
                .severity = (try colStr(a, wq, 0)) orelse "info",
                .code = (try colStr(a, wq, 1)) orelse "",
                .trust_level = (try colStr(a, wq, 2)) orelse "full",
                .message = (try colStr(a, wq, 3)) orelse "",
                .details_json = try colStr(a, wq, 4),
            });
        }
    }
    {
        const nq = try database.prepare("SELECT severity,code,message FROM notes WHERE target_id=?1 ORDER BY note_id");
        defer nq.finalize();
        try nq.bindInt(1, tid);
        while (try nq.step() == .row) {
            const sev = (try colStr(a, nq, 0)) orelse "info";
            const code = (try colStr(a, nq, 1)) orelse "";
            const msg = (try colStr(a, nq, 2)) orelse "";
            var dup = false;
            for (notes_list.items) |existing| {
                if (std.mem.eql(u8, existing.code, code) and std.mem.eql(u8, existing.message, msg)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                try notes_list.append(a, .{
                    .severity = sev,
                    .code = code,
                    .trust_level = if (std.mem.eql(u8, sev, "caveat")) "caveat" else if (std.mem.eql(u8, sev, "error")) "degraded" else "full",
                    .message = msg,
                });
            }
        }
    }
    t.notes = notes_list.items;

    if (std.mem.eql(u8, t.kind, "model_explore") or std.mem.eql(u8, t.kind, "fuzz")) {
        const model_sql = try std.fmt.allocPrintSentinel(
            a,
            "SELECT mode,verdict,extent,depth_limit,max_depth_reached,total_states,total_steps,verify_mode,outside_rejects," ++
                "{s} AS cycle_start_step,{s} AS bounded_reason,{s} AS k_bound,{s} AS actions_checked,{s} AS por_mode,{s} AS por_disabled_reason,{s} AS dedup_mode " ++
                "FROM model_runs WHERE target_id=?1",
            .{
                if (caps.model_has_cycle_start) "cycle_start_step" else "NULL",
                if (caps.model_has_bounded_reason) "bounded_reason" else "NULL",
                if (caps.model_has_k_bound) "k_bound" else "NULL",
                if (caps.model_has_actions_checked) "actions_checked" else "NULL",
                if (caps.model_has_por_mode) "por_mode" else "NULL",
                if (caps.model_has_por_disabled_reason) "por_disabled_reason" else "NULL",
                if (caps.model_has_dedup_mode) "dedup_mode" else "NULL",
            },
            0,
        );
        const mq = try database.prepare(model_sql);
        defer mq.finalize();
        try mq.bindInt(1, tid);
        if (try mq.step() == .row) {
            t.model_run = .{
                .mode = (try colStr(a, mq, 0)) orelse "",
                .verdict = (try colStr(a, mq, 1)) orelse "",
                .extent = try colStr(a, mq, 2),
                .depth_limit = try colStrAny(a, mq, 3),
                .max_depth_reached = colInt(mq, 4),
                .total_states = colInt(mq, 5),
                .total_steps = colInt(mq, 6),
                .verify_mode = try colStr(a, mq, 7),
                .outside_rejects = colInt(mq, 8),
                .cycle_start_step = colInt(mq, 9),
                .bounded_reason = try colStr(a, mq, 10),
                .k_bound = colInt(mq, 11),
                .actions_checked = colInt(mq, 12),
                .por_mode = try colStr(a, mq, 13),
                .por_disabled_reason = try colStr(a, mq, 14),
                .dedup_mode = try colStr(a, mq, 15),
            };
        }
    }

    if (std.mem.eql(u8, t.kind, "model_explore")) {
        var rules: std.ArrayList(ModelRuleRow) = .empty;
        const rq = try database.prepare("SELECT name,rule_kind,verdict,hit_count,blamed FROM model_rules WHERE target_id=?1 ORDER BY rule_id");
        defer rq.finalize();
        try rq.bindInt(1, tid);
        while (try rq.step() == .row) {
            try rules.append(a, .{
                .name = (try colStr(a, rq, 0)) orelse "",
                .rule_kind = (try colStr(a, rq, 1)) orelse "",
                .verdict = (try colStr(a, rq, 2)) orelse "",
                .hit_count = colInt(rq, 3),
                .blamed = (colInt(rq, 4) orelse 0) != 0,
            });
        }
        t.model_rules = rules.items;

        var dead: std.ArrayList([]const u8) = .empty;
        const eq = try database.prepare("SELECT event_name FROM model_events WHERE target_id=?1 AND times_enabled=0 ORDER BY event_name");
        defer eq.finalize();
        try eq.bindInt(1, tid);
        while (try eq.step() == .row) {
            if (try colStr(a, eq, 0)) |ev| try dead.append(a, ev);
        }
        t.dead_events = dead.items;

        var steps: std.ArrayList(ModelTraceStepRow) = .empty;
        const sq = try database.prepare(
            "SELECT trace_id,trace_purpose,rule_name,step_idx,event_name,state_before_json,state_after_json,diff_json " ++
                "FROM model_trace_steps WHERE target_id=?1 ORDER BY trace_id, step_idx",
        );
        defer sq.finalize();
        try sq.bindInt(1, tid);
        while (try sq.step() == .row) {
            try steps.append(a, .{
                .trace_id = colInt(sq, 0) orelse 0,
                .trace_purpose = (try colStr(a, sq, 1)) orelse "",
                .rule_name = (try colStr(a, sq, 2)) orelse "",
                .step_idx = colInt(sq, 3) orelse 0,
                .event_name = try colStr(a, sq, 4),
                .state_before_json = (try colStr(a, sq, 5)) orelse "",
                .state_after_json = (try colStr(a, sq, 6)) orelse "",
                .diff_json = (try colStr(a, sq, 7)) orelse "{}",
            });
        }
        t.model_trace_steps = steps.items;
    }

    if (std.mem.eql(u8, t.kind, "solve") or std.mem.eql(u8, t.kind, "model_explore")) {
        const solve_sql = try std.fmt.allocPrintSentinel(
            a,
            "SELECT claim_id,name,query_kind,verdict,wall_ns,clauses,conflicts,conflict_budget,decisions,propagations,assumptions_json,error_message," ++
                "{s} AS certified,{s} AS certify_requested,{s} AS proof_steps,{s} AS unsat_core_json,{s} AS dropped_hypotheses_json,{s} AS vacuous,{s} AS vacuity_status,{s} AS necessity_status,{s} AS expect_mode,{s} AS diagnostic_json " ++
                "FROM solve_claims WHERE target_id=?1 ORDER BY claim_id",
            .{
                if (caps.solve_has_certified) "certified" else "0",
                if (caps.solve_has_certify_requested) "certify_requested" else "0",
                if (caps.solve_has_proof_steps) "proof_steps" else "NULL",
                if (caps.solve_has_unsat_core) "unsat_core_json" else "NULL",
                if (caps.solve_has_dropped_hypotheses) "dropped_hypotheses_json" else "NULL",
                if (caps.solve_has_vacuous) "vacuous" else "0",
                if (caps.solve_has_vacuity_status) "vacuity_status" else "NULL",
                if (caps.solve_has_necessity_status) "necessity_status" else "NULL",
                if (caps.solve_has_expect_mode) "expect_mode" else "NULL",
                if (caps.solve_has_diagnostic) "diagnostic_json" else "NULL",
            },
            0,
        );
        const cq = try database.prepare(solve_sql);
        defer cq.finalize();
        try cq.bindInt(1, tid);
        var claims: std.ArrayList(SolveClaimRow) = .empty;
        while (try cq.step() == .row) {
            const cid = colInt(cq, 0) orelse 0;
            var ops: std.ArrayList(BlastOpRow) = .empty;
            const oq = try database.prepare(
                "SELECT op_name,width_bits,op_count,clauses_added FROM solve_blast_ops " ++
                    "WHERE claim_id=?1 AND op_name<>'query_and_domain' ORDER BY clauses_added DESC, op_name, width_bits",
            );
            defer oq.finalize();
            try oq.bindInt(1, cid);
            while (try oq.step() == .row) {
                try ops.append(a, .{
                    .op_name = (try colStr(a, oq, 0)) orelse "",
                    .width_bits = colInt(oq, 1) orelse 0,
                    .op_count = colInt(oq, 2) orelse 0,
                    .clauses_added = colInt(oq, 3) orelse 0,
                });
            }

            var faults: std.ArrayList(EvalFaultRow) = .empty;
            const fq = try database.prepare(
                "SELECT node_id,label,op_name,width_bits,value_u64,signed_i64,defined,claim_holds " ++
                    "FROM solve_eval_nodes WHERE claim_id=?1 AND solution_index=0 AND is_fault_origin=1 ORDER BY node_id",
            );
            defer fq.finalize();
            try fq.bindInt(1, cid);
            while (try fq.step() == .row) {
                try faults.append(a, .{
                    .node_id = colInt(fq, 0) orelse 0,
                    .label = (try colStr(a, fq, 1)) orelse "",
                    .op_name = (try colStr(a, fq, 2)) orelse "",
                    .width_bits = colInt(fq, 3),
                    .value_u64 = try colStrAny(a, fq, 4),
                    .signed_i64 = colInt(fq, 5),
                    .defined = (colInt(fq, 6) orelse 1) != 0,
                    .claim_holds = colInt(fq, 7),
                });
            }

            var vars: std.ArrayList(SolveVarRow) = .empty;
            const vq = try database.prepare(
                "SELECT name,sort,width_bits,value_u64,signed_i64,boundary_tag " ++
                    "FROM solve_variables WHERE claim_id=?1 AND solution_index=0 ORDER BY var_order",
            );
            defer vq.finalize();
            try vq.bindInt(1, cid);
            while (try vq.step() == .row) {
                try vars.append(a, .{
                    .name = (try colStr(a, vq, 0)) orelse "",
                    .sort = (try colStr(a, vq, 1)) orelse "number",
                    .width_bits = colInt(vq, 2) orelse 0,
                    .value_u64 = try colStrAny(a, vq, 3),
                    .signed_i64 = colInt(vq, 4),
                    .boundary_tag = try colStr(a, vq, 5),
                });
            }

            const verdict_str = (try colStr(a, cq, 3)) orelse "";
            try claims.append(a, .{
                .claim_id = cid,
                .name = (try colStr(a, cq, 1)) orelse "",
                .query_kind = (try colStr(a, cq, 2)) orelse "",
                .verdict = verdict_str,
                .wall_ns = colInt(cq, 4),
                .clauses = colInt(cq, 5),
                .conflicts = colInt(cq, 6),
                .conflict_budget = (try colStrAny(a, cq, 7)) orelse "0",
                .decisions = colInt(cq, 8),
                .propagations = colInt(cq, 9),
                .assumptions_json = try colStr(a, cq, 10),
                .error_message = try colStr(a, cq, 11),
                .certified = (colInt(cq, 12) orelse 0) != 0,
                .certify_requested = (colInt(cq, 13) orelse 0) != 0,
                .proof_steps = colInt(cq, 14),
                .unsat_core_json = try colStr(a, cq, 15),
                .dropped_hypotheses_json = try colStr(a, cq, 16),
                .vacuous = ((colInt(cq, 17) orelse 0) != 0) or std.mem.eql(u8, verdict_str, "Vacuous"),
                .vacuity_status = try colStr(a, cq, 18),
                .necessity_status = try colStr(a, cq, 19),
                .expect_mode = try colStr(a, cq, 20),
                .diagnostic_json = try colStr(a, cq, 21),
                .blast_ops = ops.items,
                .fault_nodes = faults.items,
                .variables = vars.items,
            });
        }
        t.solve_claims = claims.items;
    }

    if (std.mem.eql(u8, t.kind, "fuzz")) {
        {
            const tq = try database.prepare(
                "SELECT elapsed_ms,attempted,accepted,decode_rejected,property_rejected,cov_edges,goals_reached,exec_per_sec " ++
                    "FROM fuzz_progress_ticks WHERE target_id=?1 ORDER BY tick_idx DESC LIMIT 1",
            );
            defer tq.finalize();
            try tq.bindInt(1, tid);
            if (try tq.step() == .row) {
                t.fuzz_tick = .{
                    .elapsed_ms = colInt(tq, 0) orelse 0,
                    .attempted = colInt(tq, 1) orelse 0,
                    .accepted = colInt(tq, 2) orelse 0,
                    .decode_rejected = colInt(tq, 3) orelse 0,
                    .property_rejected = colInt(tq, 4) orelse 0,
                    .cov_edges = colInt(tq, 5),
                    .goals_reached = colInt(tq, 6) orelse 0,
                    .exec_per_sec = colReal(tq, 7),
                };
            }
        }
        {
            const gq = try database.prepare("SELECT name FROM fuzz_goals WHERE target_id=?1 AND required=1 AND reached=0 ORDER BY goal_id");
            defer gq.finalize();
            try gq.bindInt(1, tid);
            var list: std.ArrayList([]const u8) = .empty;
            while (try gq.step() == .row) {
                if (try colStr(a, gq, 0)) |g| try list.append(a, g);
            }
            t.fuzz_unreached_goals = list.items;
        }
        {
            const fq = try database.prepare(
                "SELECT f.finding_kind,f.message,f.original_bytes,f.minimized_bytes,f.breadcrumbs_json,f.trace_complete,f.dropped_trace_events," ++
                    "w.sha256,w.shown_text " ++
                    "FROM fuzz_findings f LEFT JOIN witnesses w ON w.witness_id=coalesce(f.minimized_witness_id,f.witness_id) " ++
                    "WHERE f.target_id=?1 ORDER BY f.finding_id",
            );
            defer fq.finalize();
            try fq.bindInt(1, tid);
            var list: std.ArrayList(FuzzFindingRow) = .empty;
            while (try fq.step() == .row) {
                try list.append(a, .{
                    .finding_kind = (try colStr(a, fq, 0)) orelse "",
                    .message = (try colStr(a, fq, 1)) orelse "",
                    .original_bytes = colInt(fq, 2) orelse 0,
                    .minimized_bytes = colInt(fq, 3),
                    .breadcrumbs_json = try colStr(a, fq, 4),
                    .trace_complete = (colInt(fq, 5) orelse 1) != 0,
                    .dropped_trace_events = colInt(fq, 6) orelse 0,
                    .witness_sha256 = try colStr(a, fq, 7),
                    .witness_shown = try colStr(a, fq, 8),
                });
            }
            t.fuzz_findings = list.items;
        }
        {
            const eq = try database.prepare(
                "SELECT name,outcome,finding_kind,trace_rules_passed FROM fuzz_examples WHERE target_id=?1 AND outcome<>'passed' ORDER BY example_id",
            );
            defer eq.finalize();
            try eq.bindInt(1, tid);
            var list: std.ArrayList(FuzzExampleFailRow) = .empty;
            while (try eq.step() == .row) {
                try list.append(a, .{
                    .name = (try colStr(a, eq, 0)) orelse "",
                    .outcome = (try colStr(a, eq, 1)) orelse "",
                    .finding_kind = try colStr(a, eq, 2),
                    .trace_rules_passed = colInt(eq, 3),
                });
            }
            t.fuzz_failed_examples = list.items;
        }
        {
            const rq = try database.prepare(
                "SELECT scope_kind,region_name,rule_kind,arg_a,arg_b,expected_count,observed_a,observed_b " ++
                    "FROM fuzz_trace_rules WHERE target_id=?1 AND passed=0 ORDER BY rule_id",
            );
            defer rq.finalize();
            try rq.bindInt(1, tid);
            var list: std.ArrayList(FuzzTraceRuleRow) = .empty;
            while (try rq.step() == .row) {
                try list.append(a, .{
                    .scope_kind = (try colStr(a, rq, 0)) orelse "",
                    .region_name = (try colStr(a, rq, 1)) orelse "",
                    .rule_kind = (try colStr(a, rq, 2)) orelse "",
                    .arg_a = (try colStr(a, rq, 3)) orelse "",
                    .arg_b = try colStr(a, rq, 4),
                    .expected_count = colInt(rq, 5),
                    .observed_a = colInt(rq, 6) orelse 0,
                    .observed_b = colInt(rq, 7) orelse 0,
                });
            }
            t.fuzz_failed_trace_rules = list.items;
        }
    }

    if ((std.mem.eql(u8, t.kind, "model_mutants") or std.mem.eql(u8, t.kind, "fuzz_mutants")) and caps.has_mutant_summaries) {
        const sq = try database.prepare(
            "SELECT s.mode,s.baseline_ok,s.baseline_status,s.total_mutants,s.killed_mutants,s.survived_mutants,s.crashed_mutants,s.errored_mutants,s.mutation_score_pct,pt.name " ++
                "FROM mutant_summaries s LEFT JOIN targets pt ON pt.target_id=s.paired_target_id WHERE s.target_id=?1",
        );
        defer sq.finalize();
        try sq.bindInt(1, tid);
        if (try sq.step() == .row) {
            t.mutant_summary = .{
                .mode = (try colStr(a, sq, 0)) orelse "",
                .baseline_ok = (colInt(sq, 1) orelse 0) != 0,
                .baseline_status = try colStr(a, sq, 2),
                .total_mutants = colInt(sq, 3) orelse 0,
                .killed_mutants = colInt(sq, 4) orelse 0,
                .survived_mutants = colInt(sq, 5) orelse 0,
                .crashed_mutants = colInt(sq, 6) orelse 0,
                .errored_mutants = colInt(sq, 7) orelse 0,
                .mutation_score_pct = colReal(sq, 8),
                .paired_target_name = try colStr(a, sq, 9),
            };
        }
    }
    if ((std.mem.eql(u8, t.kind, "model_mutants") or std.mem.eql(u8, t.kind, "fuzz_mutants")) and caps.has_mutant_results) {
        const mq = try database.prepare(
            "SELECT slot,name,outcome,kill_kind,primary_rule,phase,witness_text,error_message " ++
                "FROM mutant_results WHERE target_id=?1 ORDER BY slot",
        );
        defer mq.finalize();
        try mq.bindInt(1, tid);
        var list: std.ArrayList(MutantItemRow) = .empty;
        while (try mq.step() == .row) {
            try list.append(a, .{
                .slot = colInt(mq, 0) orelse 0,
                .name = (try colStr(a, mq, 1)) orelse "",
                .outcome = (try colStr(a, mq, 2)) orelse "",
                .kill_kind = try colStr(a, mq, 3),
                .primary_rule = try colStr(a, mq, 4),
                .phase = try colStr(a, mq, 5),
                .witness_text = try colStr(a, mq, 6),
                .error_message = try colStr(a, mq, 7),
            });
        }
        t.mutant_results = list.items;
    }

    if (std.mem.eql(u8, t.kind, "bench_workload") or std.mem.eql(u8, t.kind, "bench_scenario")) {
        {
            const cq = try database.prepare(
                "SELECT label,failed_stage,failed_reason FROM bench_cases WHERE target_id=?1 AND probe_seq=0 AND failed_stage IS NOT NULL ORDER BY case_index",
            );
            defer cq.finalize();
            try cq.bindInt(1, tid);
            var list: std.ArrayList(BenchCaseFailRow) = .empty;
            while (try cq.step() == .row) {
                try list.append(a, .{
                    .label = (try colStr(a, cq, 0)) orelse "",
                    .failed_stage = (try colStr(a, cq, 1)) orelse "",
                    .failed_reason = try colStr(a, cq, 2),
                });
            }
            t.bench_failed_cases = list.items;
        }
        {
            const fits = "FROM bench_growth_fits WHERE target_id=?1 ORDER BY fit_id";
            const columns = "SELECT axis_name,metric,points,exponent,r2,class,unsettled_reason,max_growth_declared,max_growth_over,";
            const fq = try database.prepare(if (try recorded_commands.hasColumn(database, "bench_growth_fits", "growth_ruled_out")) columns ++ "growth_ruled_out " ++ fits else columns ++ "NULL " ++ fits);
            defer fq.finalize();
            try fq.bindInt(1, tid);
            var list: std.ArrayList(BenchFitRow) = .empty;
            while (try fq.step() == .row) {
                try list.append(a, .{
                    .axis_name = (try colStr(a, fq, 0)) orelse "",
                    .metric = (try colStr(a, fq, 1)) orelse "",
                    .points = colInt(fq, 2) orelse 0,
                    .exponent = colReal(fq, 3),
                    .r2 = colReal(fq, 4),
                    .class = (try colStr(a, fq, 5)) orelse "",
                    .unsettled_reason = try colStr(a, fq, 6),
                    .max_growth_declared = try colStr(a, fq, 7),
                    .max_growth_over = (colInt(fq, 8) orelse 0) != 0,
                    .growth_ruled_out = colReal(fq, 9),
                });
            }
            t.bench_fits = list.items;
        }
    }

    if (caps.has_assurance_view) {
        const aq = try database.prepare(
            "SELECT claim_count,certifiable_claims,certified_claims,certify_requested_claims,vacuity_checked_claims,vacuity_ignored_claims," ++
                "necessity_checked_claims,redundant_hypotheses_claims,max_budget_pct," ++
                "model_mode,model_extent,bounded_reason,dedup_mode,por_mode,por_disabled_reason,verify_mode,total_states,goals_reached,goals_total,dead_events," ++
                "fuzz_attempted,fuzz_accepted,fuzz_accepted_pct,fuzz_decode_rejected,fuzz_property_rejected,fuzz_goals_reached,fuzz_goals_total,fuzz_examples_total,fuzz_retained_witnesses,fuzz_trace_rules_passed,fuzz_trace_rules_total," ++
                "total_mutants,killed_mutants,survived_mutants,mutation_score_pct,paired_target_id," ++
                "paired_fuzz_id,paired_fuzz_name,paired_fuzz_status,paired_mutants_id,paired_mutation_score_pct,paired_symbolic_id,paired_spec_id,evidence_summary " ++
                "FROM v_assurance_summary WHERE target_id=?1",
        );
        defer aq.finalize();
        try aq.bindInt(1, tid);
        if (try aq.step() == .row) {
            t.assurance = .{
                .claim_count = colInt(aq, 0) orelse 0,
                .certifiable_claims = colInt(aq, 1) orelse 0,
                .certified_claims = colInt(aq, 2) orelse 0,
                .certify_requested_claims = colInt(aq, 3) orelse 0,
                .vacuity_checked_claims = colInt(aq, 4) orelse 0,
                .vacuity_ignored_claims = colInt(aq, 5) orelse 0,
                .necessity_checked_claims = colInt(aq, 6) orelse 0,
                .redundant_hypotheses_claims = colInt(aq, 7) orelse 0,
                .max_budget_pct = colReal(aq, 8),
                .model_mode = try colStr(a, aq, 9),
                .model_extent = try colStr(a, aq, 10),
                .bounded_reason = try colStr(a, aq, 11),
                .dedup_mode = try colStr(a, aq, 12),
                .por_mode = try colStr(a, aq, 13),
                .por_disabled_reason = try colStr(a, aq, 14),
                .verify_mode = try colStr(a, aq, 15),
                .total_states = colInt(aq, 16),
                .goals_reached = colInt(aq, 17),
                .goals_total = colInt(aq, 18),
                .dead_events = colInt(aq, 19),
                .fuzz_attempted = colInt(aq, 20),
                .fuzz_accepted = colInt(aq, 21),
                .fuzz_accepted_pct = colReal(aq, 22),
                .fuzz_decode_rejected = colInt(aq, 23),
                .fuzz_property_rejected = colInt(aq, 24),
                .fuzz_goals_reached = colInt(aq, 25),
                .fuzz_goals_total = colInt(aq, 26),
                .fuzz_examples_total = colInt(aq, 27),
                .fuzz_retained_witnesses = colInt(aq, 28),
                .fuzz_trace_rules_passed = colInt(aq, 29),
                .fuzz_trace_rules_total = colInt(aq, 30),
                .total_mutants = colInt(aq, 31),
                .killed_mutants = colInt(aq, 32),
                .survived_mutants = colInt(aq, 33),
                .mutation_score_pct = colReal(aq, 34),
                .paired_target_id = colInt(aq, 35),
                .paired_fuzz_id = colInt(aq, 36),
                .paired_fuzz_name = try colStr(a, aq, 37),
                .paired_fuzz_status = try colStr(a, aq, 38),
                .paired_mutants_id = colInt(aq, 39),
                .paired_mutation_score_pct = colReal(aq, 40),
                .paired_symbolic_id = colInt(aq, 41),
                .paired_spec_id = colInt(aq, 42),
                .evidence_summary = try colStr(a, aq, 43),
            };
        }
    }

    // Derive the extra counters from per-claim evidence so older /2 reports
    // can still be opened without querying newly added view columns.
    if (t.assurance) |*summary| {
        summary.necessity_checked_claims = 0;
        for (t.solve_claims) |c| {
            const nec = c.necessity_status orelse "";
            const vac = c.vacuity_status orelse "";
            if (std.mem.eql(u8, nec, "necessary") or std.mem.eql(u8, nec, "redundant")) summary.necessity_checked_claims += 1;
            if (std.mem.eql(u8, nec, "budget_skipped")) summary.necessity_skipped_claims += 1;
            if (std.mem.eql(u8, vac, "incomplete") or std.mem.eql(u8, c.verdict, "Incomplete")) summary.vacuity_incomplete_claims += 1;
            if (c.vacuous or std.mem.eql(u8, vac, "vacuous") or std.mem.eql(u8, c.verdict, "Vacuous")) summary.vacuous_claims += 1;
            if (std.mem.eql(u8, vac, "skipped_literal_false") or std.mem.eql(u8, c.verdict, "Disabled")) summary.disabled_claims += 1;
        }
    }
    try classifyTarget(a, &t);
    return t;
}

/// What ended a target from outside. A recording of 0.11 or earlier says it
/// only in the words of its summary.
pub fn stoppedBy(a: Allocator, database: db.Database, caps: SchemaCaps, target_id: i64, status: []const u8, summary: ?[]const u8) !?[]const u8 {
    if (caps.targets_have_stopped_by) {
        const query = try database.prepare("SELECT stopped_by FROM targets WHERE target_id=?1");
        defer query.finalize();
        try query.bindInt(1, target_id);
        return if (try query.step() == .row) try colStr(a, query, 0) else null;
    }
    if (!std.mem.eql(u8, status, "error")) return null;
    const said = summary orelse return null;
    if (std.mem.eql(u8, said, interrupted_text) or std.mem.eql(u8, said, std.fmt.comptimePrint("Worker terminated with Windows exception 0x{X:0>8}", .{windows_interrupt}))) return @tagName(StopCause.interrupted);
    return if (std.mem.eql(u8, said, "Target exceeded its deadline")) @tagName(StopCause.deadline) else null;
}

/// Where a report lists a target. Only a status that says so is a pass.
const Standing = enum { act, not_run, passed };

fn standing(status: []const u8, stopped_by: ?[]const u8) Standing {
    const known = std.meta.stringToEnum(Status, status) orelse return .not_run;
    if (known == .nothing_to_check) return .not_run;
    if (stopped_by) |cause| return if (std.mem.eql(u8, cause, @tagName(StopCause.interrupted))) .not_run else .act;
    return switch (known) {
        .verified, .improved => .passed,
        .passed_bounded, .inconclusive, .finding, .@"error" => .act,
        .nothing_to_check => unreachable,
    };
}

/// Why a target that is `not_run` was not checked. A recording can end while
/// a target runs, and a suite can still be writing it.
fn notRunReason(status: []const u8, stopped_by: ?[]const u8, writer_gone: ?bool, summary: ?[]const u8) []const u8 {
    if (hadNothing(status) and stopped_by == null) return summary orelse "It had nothing to check";
    if (std.mem.eql(u8, status, "pending")) return "not started";
    if (std.mem.eql(u8, status, "running")) return if (writer_gone == false) "running now" else "started and not finished";
    if (stopped_by != null) return "interrupted";
    return "its status is unknown to this release";
}

fn classifyTarget(a: Allocator, t: *TargetReportData) !void {
    var caveats: std.ArrayList([]const u8) = .empty;
    for (t.notes) |n| {
        if (!std.mem.eql(u8, n.severity, "info") or std.mem.eql(u8, n.trust_level, "caveat") or std.mem.eql(u8, n.trust_level, "degraded")) {
            if (n.code.len > 0) try caveats.append(a, n.code);
        }
    }
    if (t.dead_events.len > 0) try caveats.append(a, "dead_events");
    if (std.mem.eql(u8, t.status, "passed_bounded")) try caveats.append(a, "passed_bounded");
    if (t.fuzz_tick) |ft| {
        if (ft.attempted > 0 and (ft.decode_rejected + ft.property_rejected) * 10 > ft.attempted * 9) {
            try caveats.append(a, "high_rejection_rate");
        }
    }
    if (t.machine_busy) try caveats.append(a, "machine_busy");
    if (t.sentinel_drift) |sd| if (@abs(sd) > 0.05) try caveats.append(a, "sentinel_drift");
    t.caveat_codes = caveats.items;

    t.priority = if (std.mem.eql(u8, t.status, "error"))
        1
    else if (std.mem.eql(u8, t.status, "finding"))
        2
    else if (std.mem.eql(u8, t.status, "inconclusive"))
        3
    else if (std.mem.eql(u8, t.status, "passed_bounded") or
        std.mem.eql(u8, t.trust_level, "caveat") or
        std.mem.eql(u8, t.trust_level, "degraded") or
        caveats.items.len > 0)
        4
    else
        5;

    if (standing(t.status, t.stopped_by) == .not_run) {
        t.priority = 6;
        t.failure_mode = "not_run";
        t.repair_class = "none";
        return;
    }
    if (t.stopped_by) |cause| {
        t.priority = 1;
        t.failure_mode = cause;
        t.repair_class = if (std.mem.eql(u8, cause, "deadline")) "resource_or_horizon_ceiling" else "artifact_or_environment_drift";
        return;
    }

    if (std.mem.eql(u8, t.kind, "solve")) {
        var first_bad: ?[]const u8 = null;
        var has_platform = false;
        var has_spec = false;
        var has_gave_up = false;
        for (t.solve_claims) |c| {
            const bad = !std.mem.eql(u8, c.verdict, "Proved") and !std.mem.eql(u8, c.verdict, "Found") and !std.mem.eql(u8, c.verdict, "Listed") and
                !(std.mem.eql(u8, c.verdict, "None") and !std.mem.eql(u8, c.expect_mode orelse "", "Satisfiable"));
            if (bad and first_bad == null) first_bad = c.verdict;
            if (std.mem.eql(u8, c.verdict, "Disagreement") or std.mem.eql(u8, c.verdict, "InvalidProof")) has_platform = true;
            if (c.vacuous or std.mem.eql(u8, c.verdict, "Vacuous") or std.mem.eql(u8, c.verdict, "Problem") or std.mem.eql(u8, c.verdict, "Disabled") or
                (std.mem.eql(u8, c.verdict, "None") and std.mem.eql(u8, c.expect_mode orelse "", "Satisfiable"))) has_spec = true;
            if (std.mem.eql(u8, c.verdict, "GaveUp") or std.mem.eql(u8, c.verdict, "Incomplete") or std.mem.eql(u8, c.necessity_status orelse "", "budget_skipped")) has_gave_up = true;
        }
        if (caveatHasCode(caveats.items, "solve_redundant_given") or
            caveatHasCode(caveats.items, "solve_disabled_by_truth_false") or
            caveatHasCode(caveats.items, "solve_vacuous_disjunction") or
            caveatHasCode(caveats.items, "solve_copy_differs"))
        {
            has_spec = true;
        }
        if (caveatHasCode(caveats.items, "solve_vacuity_check_capped") or
            caveatHasCode(caveats.items, "solve_necessity_check_gave_up"))
        {
            has_gave_up = true;
        }
        t.failure_mode = first_bad orelse (if (caveats.items.len > 0) caveats.items[0] else t.status);
        t.repair_class = if (has_platform)
            "platform_defect"
        else if (has_spec)
            "spec_or_invariant_defect"
        else if (has_gave_up)
            "resource_or_horizon_ceiling"
        else if (caveatHasCode(caveats.items, "solve_certify_budget_exceeded"))
            "artifact_or_environment_drift"
        else
            "code_defect";
        return;
    }

    if (std.mem.eql(u8, t.kind, "model_mutants") or std.mem.eql(u8, t.kind, "fuzz_mutants")) {
        // A broken reduction invalidates the result even if another worker timed out.
        for ([_][]const u8{ "InvalidReduction", "TimedOut", "BoundedMiss" }) |outcome| {
            for (t.mutant_results) |r| {
                if (!std.mem.eql(u8, r.outcome, outcome)) continue;
                t.failure_mode = outcome;
                t.repair_class = if (std.mem.eql(u8, outcome, "InvalidReduction")) "spec_or_invariant_defect" else "resource_or_horizon_ceiling";
                return;
            }
        }
        const survived = if (t.mutant_summary) |ms| ms.survived_mutants > 0 else std.mem.eql(u8, t.status, "finding");
        t.failure_mode = if (t.mutant_summary) |ms| (if (!ms.baseline_ok) "baseline_failed" else if (ms.survived_mutants > 0) "survived_mutants" else t.status) else t.status;
        t.repair_class = if (survived or std.mem.eql(u8, t.status, "finding") or std.mem.eql(u8, t.status, "inconclusive"))
            "spec_or_invariant_defect"
        else if (caveatHasCode(caveats.items, "fuzz_build_required_for_mutant_exploration"))
            "artifact_or_environment_drift"
        else
            "spec_or_invariant_defect";
        return;
    }

    if (std.mem.eql(u8, t.kind, "model_explore")) {
        const mv = if (t.model_run) |mr| mr.verdict else t.status;
        const me = if (t.model_run) |mr| mr.extent orelse "" else "";
        t.failure_mode = mv;
        var has_platform = std.mem.eql(u8, mv, "Disagreement") or std.mem.eql(u8, mv, "InvalidProof");
        for (t.solve_claims) |c| {
            if (std.mem.eql(u8, c.verdict, "Disagreement") or std.mem.eql(u8, c.verdict, "InvalidProof")) has_platform = true;
        }
        if (has_platform) {
            t.repair_class = "platform_defect";
        } else if (std.mem.eql(u8, mv, "Broken") or std.mem.eql(u8, mv, "Stuck") or std.mem.eql(u8, mv, "WeakProgressWitness") or std.mem.eql(u8, mv, "VacuousAction") or std.mem.eql(u8, mv, "PorUnsound") or std.mem.eql(u8, mv, "KeyCollision")) {
            t.repair_class = "spec_or_invariant_defect";
        } else if (std.mem.eql(u8, t.status, "inconclusive") and std.mem.eql(u8, mv, "GaveUp")) {
            t.repair_class = "resource_or_horizon_ceiling";
        } else if (std.mem.eql(u8, t.status, "inconclusive") and std.mem.eql(u8, me, "Bounded")) {
            t.repair_class = "search_or_generator_blind_spot";
        } else if (std.mem.eql(u8, t.status, "inconclusive")) {
            t.repair_class = "spec_or_invariant_defect";
        } else if (std.mem.eql(u8, t.status, "passed_bounded")) {
            t.repair_class = "resource_or_horizon_ceiling";
        } else if (caveatHasCode(caveats.items, "solve_certify_budget_exceeded")) {
            t.repair_class = "artifact_or_environment_drift";
            if (std.mem.eql(u8, mv, "Holds") or std.mem.eql(u8, mv, "passed")) t.failure_mode = "solve_certify_budget_exceeded";
        } else if ((std.mem.eql(u8, t.status, "verified") or std.mem.eql(u8, t.status, "improved")) and (t.dead_events.len > 0 or caveatHasCode(caveats.items, "symbolic_goals_unchecked") or caveatHasCode(caveats.items, "custom_key_new_states_verify"))) {
            t.repair_class = "spec_or_invariant_defect";
            t.failure_mode = if (t.dead_events.len > 0) "dead_events" else if (caveatHasCode(caveats.items, "symbolic_goals_unchecked")) "symbolic_goals_unchecked" else "custom_key_new_states_verify";
        } else {
            t.repair_class = "code_defect";
        }
        return;
    }

    if (std.mem.eql(u8, t.kind, "fuzz")) {
        if (t.fuzz_findings.len > 0) {
            t.failure_mode = t.fuzz_findings[0].finding_kind;
        } else if (t.fuzz_failed_examples.len > 0) {
            t.failure_mode = t.fuzz_failed_examples[0].finding_kind orelse t.fuzz_failed_examples[0].outcome;
        } else if (caveatHasCode(caveats.items, "high_rejection_rate")) {
            t.failure_mode = "high_rejection_rate";
        } else if (caveatHasCode(caveats.items, "fuzz_build_required")) {
            t.failure_mode = "fuzz_build_required";
        } else t.failure_mode = t.status;

        if (std.mem.eql(u8, t.status, "inconclusive") or caveatHasCode(caveats.items, "high_rejection_rate")) {
            t.repair_class = "search_or_generator_blind_spot";
        } else if (std.mem.eql(u8, t.failure_mode, "timeout") or std.mem.eql(u8, t.failure_mode, "oom")) {
            t.repair_class = "resource_or_horizon_ceiling";
        } else if (std.mem.eql(u8, t.failure_mode, "decode_failed") or caveatHasCode(caveats.items, "saved_example_drift") or caveatHasCode(caveats.items, "fuzz_build_required")) {
            t.repair_class = "artifact_or_environment_drift";
        } else {
            t.repair_class = "code_defect";
        }
        return;
    }

    if (std.mem.eql(u8, t.kind, "bench_workload") or std.mem.eql(u8, t.kind, "bench_scenario")) {
        var over = false;
        var unsettled = false;
        for (t.bench_fits) |f| {
            if (f.max_growth_over) over = true;
            if (f.unsettled_reason != null) unsettled = true;
        }
        var setup_fail = false;
        var run_fail = false;
        for (t.bench_failed_cases) |c| {
            if (std.mem.eql(u8, c.failed_stage, "setup")) setup_fail = true;
            if (std.mem.eql(u8, c.failed_stage, "run")) run_fail = true;
        }
        t.failure_mode = if (t.bench_failed_cases.len > 0)
            "bench_case_failed"
        else if (over)
            "max_growth_exceeded"
        else if (caveatHasCode(caveats.items, "max_growth_cannot_be_checked"))
            "max_growth_cannot_be_checked"
        else if (t.machine_busy)
            "machine_busy"
        else if (t.sentinel_drift != null and @abs(t.sentinel_drift.?) > 0.05)
            "sentinel_drift"
        else if (unsettled)
            "unsettled_growth_fit"
        else
            t.status;
        // Keep the order in v_repair_queue. A crash takes priority over
        // anything that limits what the measurements can tell us.
        t.repair_class = if (setup_fail)
            "spec_or_invariant_defect"
        else if (run_fail and std.mem.eql(u8, t.status, "finding"))
            "code_defect"
        else if (std.mem.eql(u8, t.status, "inconclusive") and std.mem.eql(u8, t.kind, "bench_workload") and caveatHasCode(caveats.items, "max_growth_cannot_be_checked"))
            "spec_or_invariant_defect"
        else if (t.machine_busy or (t.sentinel_drift != null and @abs(t.sentinel_drift.?) > 0.05) or caveatHasCode(caveats.items, "instrumented"))
            "artifact_or_environment_drift"
        else if (std.mem.eql(u8, t.status, "finding"))
            "code_defect"
        else
            "resource_or_horizon_ceiling";
        return;
    }

    t.failure_mode = t.status;
    t.repair_class = if (std.mem.eql(u8, t.trust_level, "degraded") or std.mem.eql(u8, t.trust_level, "caveat"))
        "artifact_or_environment_drift"
    else
        "code_defect";
}

fn caveatHasCode(codes: []const []const u8, wanted: []const u8) bool {
    for (codes) |c| if (std.mem.eql(u8, c, wanted)) return true;
    return false;
}

/// The exit code of the run that a recording is of. `worst` is that of its
/// targets.
fn runExitCode(status: []const u8, worst: u8) u8 {
    if (std.mem.eql(u8, status, "interrupted")) return 130;
    if (std.mem.eql(u8, status, "error")) return @max(worst, 2);
    if (std.mem.eql(u8, status, "completed") or std.mem.eql(u8, status, "findings")) return worst;
    // It has not finished, so it has not passed.
    return @max(worst, 1);
}

fn targetExitCode(status: []const u8) u8 {
    if (std.mem.eql(u8, status, "verified") or std.mem.eql(u8, status, "passed_bounded") or std.mem.eql(u8, status, "improved")) return 0;
    if (std.mem.eql(u8, status, "error")) return 2;
    if (hadNothing(status)) return nothing_exit;
    return 1;
}

fn hadNothing(status: []const u8) bool {
    return std.mem.eql(u8, status, @tagName(Status.nothing_to_check));
}

/// How to call a recording in which no target had anything to check.
fn emptyOf(nothing: usize, unrecorded: usize) verdicts.Empty {
    return if (nothing == unrecorded) .recordings else .targets;
}

fn renderModelStep(doc: *agent.Doc, step: ModelTraceStepRow) void {
    const ev = step.event_name orelse "<init>";
    doc.p("    [{d}] {s} ({s}) -> state={s}", .{
        step.step_idx,
        ev,
        step.trace_purpose,
        agent.cut(step.state_after_json, 160),
    });
    if (step.diff_json.len > 2 and !std.mem.eql(u8, step.diff_json, "{}")) {
        doc.p(" diff={s}", .{agent.cut(step.diff_json, 120)});
    }
    doc.raw("\n");
}

fn renderModelFindings(doc: *agent.Doc, a: Allocator, t: TargetReportData) void {
    if (t.model_run) |mr| {
        doc.p("- model: mode `{s}` | verdict `{s}`", .{ mr.mode, mr.verdict });
        if (mr.extent) |ext| doc.p(" ({s})", .{ext});
        if (mr.max_depth_reached) |d| doc.p(" | depth {d}", .{d});
        if (mr.depth_limit) |dl| doc.p("/{s}", .{dl});
        if (mr.k_bound) |kb| doc.p(" | k_bound {d}", .{kb});
        if (mr.actions_checked) |ac| doc.p(" | actions_checked {d}", .{ac});
        if (mr.total_states) |s| doc.p(" | states {d}", .{s});
        if (mr.total_steps) |s| doc.p(" | steps {d}", .{s});
        if (mr.cycle_start_step) |cs| doc.p(" | cycle_start_step {d}", .{cs});
        if (mr.bounded_reason) |br| if (!std.mem.eql(u8, br, "None")) doc.p(" | bounded_reason `{s}`", .{br});
        if (mr.por_mode) |pm| if (pm.len > 0) doc.p(" | por `{s}`", .{pm});
        if (mr.por_disabled_reason) |pr| if (pr.len > 0) doc.p(" | por_disabled `{s}`", .{pr});
        if (mr.dedup_mode) |dm| if (dm.len > 0) doc.p(" | dedup `{s}`", .{dm});
        if (mr.verify_mode) |vm| if (vm.len > 0) doc.p(" | verify `{s}`", .{vm});
        if (mr.outside_rejects) |orj| if (orj > 0) doc.p(" | outside_rejects {d}", .{orj});
        doc.raw("\n");
    }

    for (t.model_rules) |r| {
        if (r.blamed or !std.mem.eql(u8, r.verdict, "held")) {
            doc.p("- rule `{s}` ({s}): {s}", .{ r.name, r.rule_kind, r.verdict });
            if (r.hit_count) |h| doc.p(" (hits={d})", .{h});
            doc.raw("\n");
        }
    }

    if (t.dead_events.len > 0) {
        doc.p("- dead events (never enabled): `{s}`\n", .{tryJoinSlice(a, t.dead_events, 12)});
    }

    if (t.model_trace_steps.len > 0) {
        // A run that reached a goal is not a counterexample.
        const first_trace_id = for (t.model_trace_steps) |st| {
            if (!std.mem.eql(u8, st.trace_purpose, "goal_witness")) break st.trace_id;
        } else t.model_trace_steps[0].trace_id;
        var steps: std.ArrayList(ModelTraceStepRow) = .empty;
        for (t.model_trace_steps) |st| {
            if (st.trace_id == first_trace_id) steps.append(a, st) catch {};
        }
        const cycle_start = if (t.model_run) |mr| mr.cycle_start_step else null;
        if (cycle_start) |cs| {
            doc.p("- lasso counterexample (repeating cycle begins at step {d}):\n", .{cs});
            var stem_evs: std.ArrayList([]const u8) = .empty;
            var cycle_evs: std.ArrayList([]const u8) = .empty;
            for (steps.items, 0..) |st, idx| {
                if (idx < 8 or idx + 4 >= steps.items.len) {
                    renderModelStep(doc, st);
                } else if (idx == 8) {
                    doc.p("    ... ({d} middle steps omitted)\n", .{steps.items.len - 12});
                }
                if (st.step_idx > 0) if (st.event_name) |ev| {
                    if (st.step_idx < cs or std.mem.eql(u8, st.trace_purpose, "lasso_stem")) {
                        stem_evs.append(a, ev) catch {};
                    } else {
                        cycle_evs.append(a, ev) catch {};
                    }
                };
            }
            doc.p("  - stem: [{s}] | cycle: [{s}] (loops back to step {d})\n", .{
                tryJoinSlice(a, stem_evs.items, stem_evs.items.len),
                tryJoinSlice(a, cycle_evs.items, cycle_evs.items.len),
                cs,
            });
        } else {
            doc.raw("- counterexample / trace:\n");
            var evs: std.ArrayList([]const u8) = .empty;
            for (steps.items, 0..) |st, idx| {
                if (idx < 8 or idx + 4 >= steps.items.len) {
                    renderModelStep(doc, st);
                } else if (idx == 8) {
                    doc.p("    ... ({d} middle steps omitted)\n", .{steps.items.len - 12});
                }
                if (st.step_idx > 0) if (st.event_name) |ev| evs.append(a, ev) catch {};
            }
            // Replay judges these two verdicts. It would call any other
            // failure of a search completed, so that test would prove nothing.
            const verdict = if (t.model_run) |mr| mr.verdict else "";
            const replayed = std.mem.eql(u8, verdict, "Violated") or std.mem.eql(u8, verdict, "Deadlock");
            if (evs.items.len > 0 and replayed) {
                doc.p("- regression test; replace your_machine with the machine this target searches:\n    expect Model.replay(your_machine, [{s}]).verdict == Completed\n", .{tryJoinSlice(a, evs.items, evs.items.len)});
            }
        }
    }

    if (t.model_run) |mr| {
        if (std.mem.eql(u8, mr.verdict, "NotInductive") or std.mem.eql(u8, mr.verdict, "Stuck") or std.mem.eql(u8, mr.verdict, "Broken")) {
            doc.raw("- disambiguation: check whether the state is reachable from `init` via `Model.explore_target`/`Model.walk_target`; if reachable, fix the transition bug; if unreachable, strengthen `Model.always` or raise `max_k` in `prove_k_inductive_target`\n");
        } else if (std.mem.eql(u8, mr.verdict, "Crashed")) {
            doc.raw("- diagnosis: recovered pre-crash snapshot from shared-memory Health breadcrumb; inspect the crashing transition/event above\n");
        } else if (std.mem.eql(u8, t.status, "passed_bounded")) {
            doc.raw("- diagnosis: bounded symbolic check held up to `k_bound` only; increase depth or switch to `prove_inductive_target`/`prove_k_inductive_target` for an unbounded proof\n");
        }
    }

    if (t.solve_claims.len > 0) {
        renderSolveClaimsDetails(doc, a, t.solve_claims);
    }
}

fn renderSolveClaimsDetails(doc: *agent.Doc, a: Allocator, claims: []const SolveClaimRow) void {
    _ = a;
    for (claims) |c| {
        const is_ok = (std.mem.eql(u8, c.verdict, "Proved") or std.mem.eql(u8, c.verdict, "Found") or std.mem.eql(u8, c.verdict, "Listed") or
            (std.mem.eql(u8, c.verdict, "None") and !std.mem.eql(u8, c.expect_mode orelse "", "Satisfiable"))) and !c.vacuous;
        doc.p("- claim `{s}` ({s}): verdict `{s}`", .{ c.name, c.query_kind, c.verdict });
        if (c.expect_mode) |em| doc.p(" [expect={s}]", .{em});
        if (c.vacuous) doc.raw(" [VACUOUS]");
        if (c.vacuity_status) |vs| if (vs.len > 0 and !std.mem.eql(u8, vs, "not_applicable")) doc.p(" [vacuity={s}]", .{vs});
        if (c.necessity_status) |ns| if (ns.len > 0 and !std.mem.eql(u8, ns, "not_checked")) doc.p(" [necessity={s}]", .{ns});
        if (c.certified) {
            if (c.proof_steps) |ps| doc.p(" [LRAT-certified: {d} steps]", .{ps}) else doc.raw(" [LRAT-certified]");
        }
        if (c.clauses) |cl| doc.p(" | clauses={d}", .{cl});
        if (c.conflicts) |cf| doc.p(" | conflicts={d}/{s}", .{ cf, c.conflict_budget });
        if (c.wall_ns) |wn| doc.p(" | wall={d:.2}ms", .{@as(f64, @floatFromInt(wn)) / 1e6});
        doc.raw("\n");

        if (c.error_message) |em| doc.p("  - error: {s}\n", .{em});
        if (c.unsat_core_json) |uc| doc.p("  - unsat_core: `{s}`\n", .{agent.cut(uc, 300)});
        if (c.dropped_hypotheses_json) |dh| doc.p("  - dropped_hypotheses: `{s}`\n", .{agent.cut(dh, 300)});
        if (c.diagnostic_json) |dj| doc.p("  - diagnostic: `{s}`\n", .{agent.cut(dj, 300)});

        if (!is_ok or c.unsat_core_json != null or c.fault_nodes.len > 0) {
            if (c.blast_ops.len > 0) {
                const top = c.blast_ops[0];
                const total_clauses = @max(c.clauses orelse 0, 1);
                var nl_clauses: i64 = 0;
                for (c.blast_ops) |op| {
                    if (std.mem.eql(u8, op.op_name, "multiply") or std.mem.eql(u8, op.op_name, "divide") or std.mem.eql(u8, op.op_name, "remainder")) {
                        nl_clauses += op.clauses_added;
                    }
                }
                const pct = @as(f64, @floatFromInt(top.clauses_added)) * 100.0 / @as(f64, @floatFromInt(total_clauses));
                doc.p("  - top blast op: `{s}` ({d}-bit, count={d}, clauses={d}, {d:.1}% of clauses)\n", .{
                    top.op_name,
                    top.width_bits,
                    top.op_count,
                    top.clauses_added,
                    pct,
                });
                if (std.mem.eql(u8, c.verdict, "GaveUp")) {
                    if (nl_clauses * 100 >= total_clauses * 40) {
                        doc.raw("  - bottleneck: nonlinear arithmetic blowup (>=40% clauses); narrow integer bit-widths or factor constant expressions\n");
                    } else if ((c.clauses orelse 0) > 50_000) {
                        doc.raw("  - bottleneck: unshared DAG expansion (>50k clauses); bind repeated subexpressions with `.shared()` or `let`\n");
                    }
                    if ((c.conflicts orelse 0) >= 5000) {
                        if (c.wall_ns) |wn| if (wn > 0) {
                            const rate = (@as(f64, @floatFromInt(c.conflicts.?)) * 1e9) / @as(f64, @floatFromInt(wn));
                            if (rate < 200.0) {
                                doc.p("  - solver throughput is {d:.0} conflicts/s (<200/s): compile and run with `--opt=speed`\n", .{rate});
                            }
                        };
                    }
                }
            }
            for (c.fault_nodes, 0..) |fn_row, idx| {
                if (idx >= 4) break;
                doc.p("  - fault origin: node #{d} `{s}` ({s}, defined={}, holds={s}, val={s})\n", .{
                    fn_row.node_id,
                    fn_row.label,
                    fn_row.op_name,
                    fn_row.defined,
                    if (fn_row.claim_holds) |ch| (if (ch != 0) "true" else "false") else "undef",
                    fn_row.value_u64 orelse "?",
                });
            }
            if (c.variables.len > 0) {
                doc.raw("  - witness assignment: ");
                const vlimit = @min(c.variables.len, 10);
                for (c.variables[0..vlimit], 0..) |v, idx| {
                    doc.p("{s}{s}={s}", .{ if (idx == 0) "" else ", ", v.name, v.value_u64 orelse "?" });
                    if (v.boundary_tag) |bt| if (bt.len > 0) doc.p("({s})", .{bt});
                }
                if (c.variables.len > vlimit) doc.p(" (+{d} more)", .{c.variables.len - vlimit});
                doc.raw("\n");
            }
        }
    }
}

fn renderMutantFindings(doc: *agent.Doc, ms_opt: ?MutantSummaryRow, rows: []const MutantItemRow) void {
    if (ms_opt) |ms| {
        doc.p("- mutants ({s}): baseline_ok={} ({s}) | killed {d}/{d}", .{
            ms.mode,
            ms.baseline_ok,
            ms.baseline_status orelse "?",
            ms.killed_mutants,
            ms.total_mutants,
        });
        if (ms.mutation_score_pct) |pct| doc.p(" ({d:.1}%)", .{pct});
        doc.p(" | survived={d}, crashed={d}, errored={d}", .{ ms.survived_mutants, ms.crashed_mutants, ms.errored_mutants });
        if (ms.paired_target_name) |pn| doc.p(" | paired_spec=`{s}`", .{pn});
        doc.raw("\n");
    }
    var killed_preview: usize = 0;
    for (rows) |r| {
        if (!std.mem.eql(u8, r.outcome, "Killed") and !std.mem.eql(u8, r.outcome, "KilledByCrash")) {
            doc.p("- mutant #{d} `{s}`: **{s}** (phase={s})", .{ r.slot, r.name, r.outcome, r.phase orelse "?" });
            if (r.error_message) |em| doc.p(" — {s}", .{agent.cut(em, 160)});
            doc.raw("\n");
        } else if (killed_preview < 6) {
            killed_preview += 1;
            doc.p("- mutant #{d} `{s}`: {s} ({s}", .{ r.slot, r.name, r.outcome, r.kill_kind orelse "?" });
            if (r.primary_rule) |pr| doc.p(", rule `{s}`", .{pr});
            doc.raw(")");
            if (r.witness_text) |wt| doc.p(" witness `{s}`", .{agent.cut(wt, 120)});
            doc.raw("\n");
        }
    }
}

fn tryJoinSlice(a: Allocator, items: []const []const u8, limit: usize) []const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (items, 0..) |it, idx| {
        if (idx == limit) {
            buf.print(a, ", ... (+{d} more)", .{items.len - limit}) catch {};
            break;
        }
        buf.print(a, "{s}{s}", .{ if (idx == 0) "" else ", ", it }) catch {};
    }
    return buf.items;
}

pub fn renderSuiteReport(a: Allocator, database: db.Database, db_path: []const u8, exe_hint: []const u8, opts: ReportOptions) ![]const u8 {
    const caps = try detectSchema(database);
    const meta: RunMetaRow = blk: {
        const mq = try database.prepare(
            "SELECT schema_version,status,command,executable,instrumented,headline_metric,counter_backend FROM run_meta WHERE id=1",
        );
        defer mq.finalize();
        if (try mq.step() != .row) return error.UnsupportedSchema;
        break :blk .{
            .schema_version = (try colStr(a, mq, 0)) orelse "unknown",
            .status = (try colStr(a, mq, 1)) orelse "unknown",
            .command = (try colStr(a, mq, 2)) orelse "",
            .executable = try colStr(a, mq, 3),
            .instrumented = (colInt(mq, 4) orelse 0) != 0,
            .headline_metric = (try colStr(a, mq, 5)) orelse "ns",
            .counter_backend = (try colStr(a, mq, 6)) orelse "none",
        };
    };

    const exe = if (meta.executable) |me| (if (me.len > 0) me else exe_hint) else exe_hint;

    var global_notes: std.ArrayList(NoteRow) = .empty;
    {
        const gq = try database.prepare("SELECT severity,code,message FROM notes WHERE target_id IS NULL ORDER BY note_id");
        defer gq.finalize();
        while (try gq.step() == .row) {
            const sev = (try colStr(a, gq, 0)) orelse "info";
            try global_notes.append(a, .{
                .severity = sev,
                .code = (try colStr(a, gq, 1)) orelse "",
                .trust_level = if (std.mem.eql(u8, sev, "caveat")) "caveat" else "full",
                .message = (try colStr(a, gq, 2)) orelse "",
            });
        }
    }

    var targets_list: std.ArrayList(TargetReportData) = .empty;
    {
        const tq = if (opts.target != null)
            try database.prepare(
                "SELECT target_id,seq_order,name,kind,module_hint,status,trust_level,summary_line,duration_ms,validity_json " ++
                    "FROM targets WHERE name=?1 ORDER BY seq_order",
            )
        else
            try database.prepare(
                "SELECT target_id,seq_order,name,kind,module_hint,status,trust_level,summary_line,duration_ms,validity_json " ++
                    "FROM targets ORDER BY seq_order",
            );
        defer tq.finalize();
        if (opts.target) |wanted| try tq.bindText(1, wanted);
        while (try tq.step() == .row) {
            try targets_list.append(a, try loadTargetData(a, database, caps, tq));
        }
        if (opts.target != null and targets_list.items.len == 0) return error.NoMatchingTargets;
    }

    var queue: std.ArrayList(TargetReportData) = .empty;
    var passed: std.ArrayList(TargetReportData) = .empty;
    var not_run: std.ArrayList(TargetReportData) = .empty;
    const writer_gone = try database.writerGone();
    var n_verified: usize = 0;
    var n_bounded: usize = 0;
    var n_improved: usize = 0;
    var n_finding: usize = 0;
    var n_inconclusive: usize = 0;
    var n_error: usize = 0;
    var n_nothing: usize = 0;
    var n_unrecorded: usize = 0;
    var exit_code: u8 = 0;

    var has_degraded = false;
    var has_caveat = false;
    var trust_codes: std.ArrayList([]const u8) = .empty;
    var repair_classes: std.ArrayList([]const u8) = .empty;

    var uncertified_claims: usize = 0;
    var uncertified_targets: usize = 0;
    var vacuity_ignored_claims: usize = 0;
    var necessity_skipped_claims: usize = 0;
    var vacuity_incomplete_claims: usize = 0;
    var conditional_models: usize = 0;
    var standalone_solve_targets: usize = 0;
    var fingerprint128_models: usize = 0;
    var new_states_models: usize = 0;

    for (global_notes.items) |gn| {
        if (!std.mem.eql(u8, gn.severity, "info")) {
            has_caveat = true;
            if (gn.code.len > 0 and !caveatHasCode(trust_codes.items, gn.code)) try trust_codes.append(a, gn.code);
        }
    }

    for (targets_list.items) |t| {
        exit_code = @max(exit_code, if (t.stopped_by == null) targetExitCode(t.status) else 2);
        if (standing(t.status, t.stopped_by) == .not_run) {
            try not_run.append(a, t);
            if (hadNothing(t.status) and t.stopped_by == null) {
                n_nothing += 1;
                if (try recorded_commands.isTrace(database, t.target_id)) n_unrecorded += 1;
            }
            continue;
        }
        if (std.mem.eql(u8, t.status, "verified")) n_verified += 1 else if (std.mem.eql(u8, t.status, "passed_bounded")) n_bounded += 1 else if (std.mem.eql(u8, t.status, "improved")) n_improved += 1 else if (std.mem.eql(u8, t.status, "finding")) n_finding += 1 else if (std.mem.eql(u8, t.status, "inconclusive")) n_inconclusive += 1 else if (std.mem.eql(u8, t.status, "error")) n_error += 1;

        if (std.mem.eql(u8, t.trust_level, "degraded")) has_degraded = true else if (std.mem.eql(u8, t.trust_level, "caveat")) has_caveat = true;
        for (t.caveat_codes) |cc| {
            has_caveat = true;
            if (!caveatHasCode(trust_codes.items, cc)) try trust_codes.append(a, cc);
        }

        for (t.solve_claims) |c| {
            if (std.mem.eql(u8, c.necessity_status orelse "", "budget_skipped")) necessity_skipped_claims += 1;
            if (std.mem.eql(u8, c.vacuity_status orelse "", "incomplete") or std.mem.eql(u8, c.verdict, "Incomplete")) vacuity_incomplete_claims += 1;
        }
        if (t.model_run) |mr| if (std.mem.eql(u8, mr.extent orelse "", "Conditional")) {
            conditional_models += 1;
        };
        if (t.assurance) |as| {
            if (as.certifiable_claims > as.certified_claims) {
                uncertified_claims += @intCast(as.certifiable_claims - as.certified_claims);
                uncertified_targets += 1;
            }
            if (as.vacuity_ignored_claims > 0) vacuity_ignored_claims += @intCast(as.vacuity_ignored_claims);
            if (std.mem.eql(u8, t.kind, "solve") and as.claim_count > 0 and as.paired_fuzz_id == null) {
                standalone_solve_targets += 1;
            }
            if (std.mem.eql(u8, t.kind, "model_explore")) {
                if (as.dedup_mode) |dm| if (std.mem.eql(u8, dm, "Fingerprint128")) {
                    fingerprint128_models += 1;
                };
                if (as.verify_mode) |vm| if (std.mem.eql(u8, vm, "NewStates")) {
                    new_states_models += 1;
                };
            }
        } else {
            var target_uncert: usize = 0;
            for (t.solve_claims) |c| {
                const certifiable = !c.vacuous and (std.mem.eql(u8, c.verdict, "Proved") or std.mem.eql(u8, c.verdict, "None"));
                if (certifiable and !c.certified) target_uncert += 1;
                if (c.vacuity_status) |vs| if (std.mem.eql(u8, vs, "ignored")) {
                    vacuity_ignored_claims += 1;
                };
            }
            if (target_uncert > 0) {
                uncertified_claims += target_uncert;
                uncertified_targets += 1;
            }
            if (std.mem.eql(u8, t.kind, "model_explore")) {
                if (t.model_run) |mr| {
                    if (mr.dedup_mode) |dm| if (std.mem.eql(u8, dm, "Fingerprint128")) {
                        fingerprint128_models += 1;
                    };
                    if (mr.verify_mode) |vm| if (std.mem.eql(u8, vm, "NewStates")) {
                        new_states_models += 1;
                    };
                }
            }
        }

        if (t.priority <= 4) {
            try queue.append(a, t);
            if (!caveatHasCode(repair_classes.items, t.repair_class)) try repair_classes.append(a, t.repair_class);
        } else {
            try passed.append(a, t);
        }
    }

    exit_code = runExitCode(meta.status, exit_code);
    // Without a single checked target there is no evidence to trust.
    const nothing = n_nothing != 0 and n_nothing == targets_list.items.len;

    std.mem.sort(TargetReportData, queue.items, {}, struct {
        fn lessThan(_: void, lhs: TargetReportData, rhs: TargetReportData) bool {
            if (lhs.priority != rhs.priority) return lhs.priority < rhs.priority;
            return lhs.seq_order < rhs.seq_order;
        }
    }.lessThan);

    if (opts.format == .json) {
        return try std.json.Stringify.valueAlloc(a, .{
            .schema_version = meta.schema_version,
            .database = db_path,
            .command = opts.command,
            .status = meta.status,
            .exit_code = exit_code,
            .instrumented = meta.instrumented,
            .trust = if (nothing) "none" else if (has_degraded) "degraded" else if (has_caveat) "caveat" else "full",
            .caveat_codes = trust_codes.items,
            .repair_classes = repair_classes.items,
            .counts = .{
                .total = targets_list.items.len,
                .verified = n_verified,
                .passed_bounded = n_bounded,
                .improved = n_improved,
                .finding = n_finding,
                .inconclusive = n_inconclusive,
                .@"error" = n_error,
                .not_run = not_run.items.len,
            },
            .writer_gone = writer_gone,
            .assurance = .{
                .uncertified_claims = uncertified_claims,
                .uncertified_targets = uncertified_targets,
                .vacuity_ignored_claims = vacuity_ignored_claims,
                .necessity_skipped_claims = necessity_skipped_claims,
                .vacuity_incomplete_claims = vacuity_incomplete_claims,
                .conditional_models = conditional_models,
                .standalone_solve_targets = standalone_solve_targets,
                .fingerprint128_models = fingerprint128_models,
                .new_states_models = new_states_models,
            },
            .global_notes = global_notes.items,
            .repair_queue = queue.items,
            .not_run = not_run.items,
            .passed = passed.items,
        }, .{ .whitespace = .indent_2 });
    }

    var doc = agent.Doc.init(a);
    const subject = opts.target orelse std.fs.path.basename(db_path);
    doc.p("# roc-star {s}: {s}\n", .{ opts.command, subject });
    doc.p("verdict: {s} (exit {d}): {d} target(s) ({d} verified, {d} bounded, {d} improved, {d} finding, {d} inconclusive, {d} error, {d} not run)\n", .{
        if (nothing) emptyOf(n_nothing, n_unrecorded).text() else meta.status,
        exit_code,
        targets_list.items.len,
        n_verified,
        n_bounded,
        n_improved,
        n_finding,
        n_inconclusive,
        n_error,
        not_run.items.len,
    });
    if (nothing) {
        doc.raw("trust: none (nothing_to_check)\n");
    } else if (has_degraded) {
        doc.p("trust: degraded ({s})\n", .{tryJoinSlice(a, trust_codes.items, 12)});
    } else if (has_caveat) {
        doc.p("trust: caveat ({s})\n", .{tryJoinSlice(a, trust_codes.items, 12)});
    } else {
        doc.raw("trust: full\n");
    }
    if (try growthLimits(a, database)) |line| doc.p("{s}\n", .{line});
    doc.p("repair_classes: {s}\n", .{if (repair_classes.items.len == 0) "none" else tryJoinSlice(a, repair_classes.items, 12)});
    doc.p("schema: {s} | db: {s} | instrumented: {s} | metric: {s}\n", .{
        meta.schema_version,
        db_path,
        if (meta.instrumented) "yes" else "no",
        meta.headline_metric,
    });

    doc.section("Findings");
    if (queue.items.len == 0) {
        doc.raw("None.\n");
    } else {
        for (queue.items, 1..) |t, idx| {
            doc.p("\n### {d}. [{s}] {s} ({s}): {s}\n", .{ idx, t.repair_class, t.name, t.kind, t.failure_mode });
            doc.p("- where: status `{s}` | trust `{s}`", .{ t.status, t.trust_level });
            if (t.module_hint) |mh| doc.p(" | module `{s}`", .{mh});
            if (t.duration_ms) |dm| doc.p(" | {d} ms", .{dm});
            doc.raw("\n");
            if (try failureReason(a, database, t.target_id)) |reason| doc.p("- why: {s}\n", .{reason});
            if (t.summary_line) |sl| doc.p("- summary: {s}\n", .{sl});

            if (std.mem.eql(u8, t.kind, "model_explore")) {
                renderModelFindings(&doc, a, t);
            } else if (std.mem.eql(u8, t.kind, "solve")) {
                renderSolveClaimsDetails(&doc, a, t.solve_claims);
            } else if (std.mem.eql(u8, t.kind, "model_mutants") or std.mem.eql(u8, t.kind, "fuzz_mutants")) {
                renderMutantFindings(&doc, t.mutant_summary, t.mutant_results);
            } else if (std.mem.eql(u8, t.kind, "fuzz")) {
                if (t.fuzz_tick) |ft| {
                    doc.p("- fuzz stats: attempted={d}, accepted={d}, decode_rejected={d}, property_rejected={d}, goals_reached={d}", .{
                        ft.attempted,
                        ft.accepted,
                        ft.decode_rejected,
                        ft.property_rejected,
                        ft.goals_reached,
                    });
                    if (t.model_run) |mr| if (mr.outside_rejects) |orj| doc.p(", model_outside={d}", .{orj});
                    if (ft.cov_edges) |ce| doc.p(", cov_edges={d}", .{ce});
                    doc.raw("\n");
                }
                if (t.fuzz_unreached_goals.len > 0) {
                    doc.p("- unreached required goals: `{s}`\n", .{tryJoinSlice(a, t.fuzz_unreached_goals, 12)});
                }
                for (t.fuzz_failed_examples) |ex| {
                    doc.p("- example `{s}`: {s}", .{ ex.name, ex.outcome });
                    if (ex.finding_kind) |fk| doc.p(" ({s})", .{fk});
                    doc.raw("\n");
                }
                for (t.fuzz_findings) |ff| {
                    doc.p("- finding `{s}`: {s} (bytes={d}", .{ ff.finding_kind, ff.message, ff.original_bytes });
                    if (ff.minimized_bytes) |mb| doc.p(" -> {d}", .{mb});
                    if (ff.witness_sha256) |sha| doc.p(", witness={s}", .{sha[0..@min(sha.len, 16)]});
                    doc.raw(")\n");
                    if (ff.witness_shown) |ws| {
                        doc.raw("  - shown witness:\n");
                        doc.block("    ", ws, 8, 240);
                    }
                    if (ff.breadcrumbs_json) |bc| if (bc.len > 2 and !std.mem.eql(u8, bc, "[]")) {
                        doc.p("  - breadcrumbs: `{s}`\n", .{agent.cut(bc, 240)});
                    };
                }
                for (t.fuzz_failed_trace_rules, 0..) |tr, ridx| {
                    if (ridx >= 6) break;
                    doc.p("- failed trace rule ({s}) in `{s}`: `{s}`", .{ tr.rule_kind, tr.region_name, tr.arg_a });
                    if (tr.expected_count) |ec| {
                        doc.p(" expected={d} observed={d}\n", .{ ec, tr.observed_a });
                    } else if (tr.arg_b) |ab| {
                        doc.p(" ({d}) vs `{s}` ({d})\n", .{ tr.observed_a, ab, tr.observed_b });
                    } else {
                        doc.p(" observed={d}\n", .{tr.observed_a});
                    }
                }
            } else if (std.mem.eql(u8, t.kind, "bench_workload") or std.mem.eql(u8, t.kind, "bench_scenario")) {
                for (t.bench_failed_cases) |bc| {
                    doc.p("- failed bench case `{s}` in {s}: {s}\n", .{ bc.label, bc.failed_stage, bc.failed_reason orelse "failed" });
                }
                for (t.bench_fits) |bf| {
                    if (bf.max_growth_over or bf.unsettled_reason != null) {
                        doc.p("- growth fit `{s}`/{s}: class=`{s}`", .{ bf.axis_name, bf.metric, bf.class });
                        if (bf.exponent) |e| doc.p(" size^{d:.2}", .{e});
                        if (bf.r2) |r2| doc.p(" (r2={d:.2}, pts={d})", .{ r2, bf.points });
                        if (bf.max_growth_declared) |mg| doc.p(" | ceiling={s} over={}", .{ mg, bf.max_growth_over });
                        if (bf.unsettled_reason) |ur| doc.p(" | unsettled: {s}", .{ur});
                        doc.raw("\n");
                    }
                }
                if (t.machine_busy) doc.raw("- validity warning: host machine was busy during measurement\n");
                if (t.sentinel_drift) |sd| if (@abs(sd) > 0.05) {
                    doc.p("- validity warning: sentinel_drift={d:.1}% (exceeds 5% threshold)\n", .{sd * 100.0});
                };
            }

            for (t.notes) |n| {
                if (!std.mem.eql(u8, n.severity, "info")) {
                    doc.p("- note [{s}] `{s}`: {s}\n", .{ n.severity, n.code, n.message });
                }
            }

            const verify = try verifyCommands(a, database, db_path, t.target_id, t.name, t.kind);
            for (verify) |command| doc.command("verify_fix", command);
            if (verify.len == 0) doc.raw("- verify_fix: the program that made this recording is not at its path any more, or is of an earlier release; build it and run its suite command again\n");
        }
    }

    if (not_run.items.len > 0) {
        doc.section("Not run");
        for (not_run.items, 0..) |t, idx| {
            if (idx >= 24) {
                doc.p("- ... ({d} more targets that were not checked)\n", .{not_run.items.len - idx});
                break;
            }
            doc.p("- `{s}` ({s}): {s}\n", .{ t.name, t.kind, notRunReason(t.status, t.stopped_by, writer_gone, t.summary_line) });
        }
    }

    doc.section("Limits");
    var any_limit = false;
    if (not_run.items.len > n_nothing or !finishedRun(meta.status)) {
        any_limit = true;
        doc.p("- {s}: {d} target(s) were not checked, and nothing is known about them\n", .{ unfinishedBecause(meta.status, writer_gone), not_run.items.len - n_nothing });
    }
    if (n_nothing > n_unrecorded) {
        any_limit = true;
        doc.p("- {d} target(s) had nothing to check, and nothing is known about them\n", .{n_nothing - n_unrecorded});
    }
    if (n_unrecorded > 0) {
        any_limit = true;
        doc.p("- {d} target(s) had no recording to replay, and nothing is known about them\n", .{n_unrecorded});
    }
    for (global_notes.items) |gn| {
        if (!std.mem.eql(u8, gn.severity, "info") or std.mem.eql(u8, gn.code, "macos_pmu_kernel_scope") or std.mem.eql(u8, gn.code, "no_pmu")) {
            any_limit = true;
            doc.p("- `{s}`: {s}\n", .{ gn.code, gn.message });
        }
    }
    if (!meta.instrumented) {
        any_limit = true;
        doc.raw("- suite binary was built without `--fuzz`; `fuzz` and `fuzz_mutants` checked examples/corpus only\n");
    }
    if (n_bounded > 0) {
        any_limit = true;
        doc.p("- {d} target(s) reported `passed_bounded`: holds only up to the finite bound (`k_bound`/`depth_limit`), not an unbounded proof\n", .{n_bounded});
    }
    if (uncertified_claims > 0) {
        any_limit = true;
        doc.p("- {d} uncertified claim(s) across {d} target(s): re-run with `--certify` for independent LRAT proof checking\n", .{ uncertified_claims, uncertified_targets });
    }
    if (vacuity_ignored_claims > 0) {
        any_limit = true;
        doc.p("- {d} claim(s) ran with `vacuity: Ignore`: premise satisfiability was not checked\n", .{vacuity_ignored_claims});
    }
    if (necessity_skipped_claims > 0) {
        any_limit = true;
        doc.p("- {d} claim(s) skipped premise necessity after reaching the conflict budget\n", .{necessity_skipped_claims});
    }
    if (vacuity_incomplete_claims > 0) {
        any_limit = true;
        doc.p("- {d} claim(s) have incomplete premise checks\n", .{vacuity_incomplete_claims});
    }
    if (conditional_models > 0) {
        any_limit = true;
        doc.p("- {d} search(es) depend on reduction assumptions. Inspect the key, fingerprint and independence notes.\n", .{conditional_models});
    }
    if (standalone_solve_targets > 0) {
        any_limit = true;
        doc.p("- {d} standalone `solve` target(s) without paired concrete fuzz cross-checking\n", .{standalone_solve_targets});
    }
    if (fingerprint128_models > 0) {
        any_limit = true;
        doc.p("- {d} `model_explore` target(s) used `Fingerprint128` probabilistic state deduplication\n", .{fingerprint128_models});
    }
    if (new_states_models > 0) {
        any_limit = true;
        doc.p("- {d} `model_explore` target(s) used `verify: NewStates` (revisited transitions skipped)\n", .{new_states_models});
    }
    for (targets_list.items) |t| {
        const message = try notJudged(a, database, t.target_id) orelse continue;
        any_limit = true;
        doc.p("- `{s}`: {s}\n", .{ t.name, message });
    }
    if (!any_limit) doc.raw("- none\n");

    if (passed.items.len > 0) {
        doc.section("Passed");
        for (passed.items, 0..) |p_t, idx| {
            if (idx >= 24) {
                doc.p("- ... ({d} more passed targets)\n", .{passed.items.len - idx});
                break;
            }
            const ev_summary = if (p_t.assurance) |as| as.evidence_summary else null;
            doc.p("- `{s}` ({s}): {s}\n", .{ p_t.name, p_t.kind, ev_summary orelse p_t.summary_line orelse p_t.status });
        }
    }

    doc.section("Next commands");
    const path = absolutePath(a, db_path);
    doc.command("re-run suite (agent)", commands.line(a, &.{ exe, "suite", "--agent" }));
    doc.command("inspect saved report JSON", commands.line(a, &.{ exe, "report", path, "--format=json" }));
    doc.command("open browser report", commands.line(a, &.{ exe, "serve", path }));

    return try a.dupe(u8, doc.buf.items);
}

fn finishedRun(status: []const u8) bool {
    return std.mem.eql(u8, status, "completed") or std.mem.eql(u8, status, "findings") or std.mem.eql(u8, status, "error");
}

fn unfinishedBecause(status: []const u8, writer_gone: ?bool) []const u8 {
    if (std.mem.eql(u8, status, "interrupted")) return "the suite was interrupted";
    if (std.mem.eql(u8, status, "error")) return "the suite stopped on an error";
    if (writer_gone) |gone| return if (gone) "the suite ended without finishing" else "the suite is still running";
    return "the suite has not finished, or ended without finishing";
}

fn absolutePath(a: Allocator, path: []const u8) []const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(profile.io(), path, a) catch path;
}

/// The commands that fail while this target's problem is there and pass once
/// it is fixed: a replay of each input that failed, and otherwise the target
/// again. Empty when no program at hand can run them.
fn verifyCommands(a: Allocator, database: db.Database, db_path: []const u8, target_id: i64, name: []const u8, kind: []const u8) ![]const []const u8 {
    const this_program = std.process.executablePathAlloc(profile.io(), a) catch null;
    const program = try recorded_commands.executable(a, profile.io(), database, target_id, this_program) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    const flags: []const []const u8 = if (agent.enabled) &.{agent.flag} else &.{};
    const offered = try recorded_commands.rows(a, database, target_id, .{ .database_path = absolutePath(a, db_path), .executable = program, .shells = &.{commands.currentShell()} });
    var replays: usize = 0;
    for (offered) |row| {
        if (row.action == .replay and row.subject_kind == .target) {
            // A lead decides nothing, so it does not stand in for the target.
            const witness = try std.fmt.allocPrint(a, "--witness={d}", .{row.witness_id.?});
            try out.append(a, commands.line(a, try std.mem.concat(a, []const u8, &.{ &.{ program, "replay", absolutePath(a, db_path), witness, commands.targetOption(a, name) }, flags })));
        }
        if (row.action != .replay or row.subject_kind != .finding) continue;
        replays += 1;
        const finding = try std.fmt.allocPrint(a, "--finding={d}", .{row.subject_id});
        try out.append(a, commands.line(a, try std.mem.concat(a, []const u8, &.{ &.{ program, "replay", absolutePath(a, db_path), finding }, flags })));
    }
    const query = try database.prepare("SELECT count(*) FROM fuzz_findings WHERE target_id=?1");
    defer query.finalize();
    try query.bindInt(1, target_id);
    _ = try query.step();
    // One input cannot show that every failure is fixed: a goal that was not
    // reached, or a finding without an input, needs the whole target.
    if (replays == 0 or query.column(0).integer != replays) {
        try out.append(a, commands.line(a, try std.mem.concat(a, []const u8, &.{ &.{program}, try recorded_commands.rerunArguments(a, database, target_id, name, kind), flags })));
    }
    return out.items;
}

/// What to do after a suite run that found something, for the console.
fn renderNext(a: Allocator, database: db.Database, db_path: []const u8, exe: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const query = try database.prepare("SELECT target_id,name,kind FROM targets WHERE status IN ('finding','error','inconclusive') ORDER BY seq_order");
    defer query.finalize();
    var shown: usize = 0;
    while (try query.step() == .row) {
        shown += 1;
        if (shown > 10) continue;
        const name = try a.dupe(u8, query.column(1).text);
        const verify = try verifyCommands(a, database, db_path, query.column(0).integer, name, try a.dupe(u8, query.column(2).text));
        if (verify.len > 0) try out.print(a, "  {s}: {s}\n", .{ name, verify[0] });
    }
    if (shown > 10) try out.print(a, "  and {d} more targets, in the report\n", .{shown - 10});
    try out.print(a, "  open the report: {s}\n", .{commands.line(a, &.{ exe, "serve", absolutePath(a, db_path) })});
    return std.fmt.allocPrint(a, "Next:\n{s}", .{out.items});
}

pub fn renderInteractiveFooter(a: Allocator, database: db.Database) ![]const u8 {
    const caps = try detectSchema(database);
    var out: std.ArrayList(u8) = .empty;
    const sql: [:0]const u8 = if (caps.has_assurance_view)
        "SELECT name,kind,status,trust_level,evidence_summary,target_id FROM v_assurance_summary ORDER BY seq_order"
    else
        "SELECT name,kind,status,trust_level,coalesce(summary_line,status),target_id FROM targets ORDER BY seq_order";
    const stmt = try database.prepare(sql);
    defer stmt.finalize();
    var checked = false;
    var n_nothing: usize = 0;
    var n_unrecorded: usize = 0;
    while (try stmt.step() == .row) {
        const name = (try colStr(a, stmt, 0)) orelse "";
        const kind = (try colStr(a, stmt, 1)) orelse "";
        const status = (try colStr(a, stmt, 2)) orelse "pending";
        const trust = (try colStr(a, stmt, 3)) orelse "full";
        const evidence = (try colStr(a, stmt, 4)) orelse status;
        const stopped_by = try stoppedBy(a, database, caps, stmt.column(5).integer, status, evidence);
        if (hadNothing(status)) {
            n_nothing += 1;
            if (try recorded_commands.isTrace(database, stmt.column(5).integer)) n_unrecorded += 1;
        } else checked = true;
        if (standing(status, stopped_by) == .not_run) {
            try out.print(a, "  [not run] {s} {s}: {s}\n", .{ kind, name, notRunReason(status, stopped_by, null, try failureReason(a, database, stmt.column(5).integer)) });
            continue;
        }
        const show_trust = (std.mem.eql(u8, trust, "caveat") or std.mem.eql(u8, trust, "degraded")) and
            (std.mem.eql(u8, status, "verified") or std.mem.eql(u8, status, "improved") or std.mem.eql(u8, status, "passed_bounded"));
        if (show_trust) {
            try out.print(a, "  [{s}/{s}] {s} {s}: {s}\n", .{ status, trust, kind, name, evidence });
        } else {
            try out.print(a, "  [{s}] {s} {s}: {s}\n", .{ status, kind, name, evidence });
        }
        if (try failureReason(a, database, stmt.column(5).integer)) |reason| if (!std.mem.eql(u8, reason, evidence)) try out.print(a, "    {s}\n", .{reason});
        if (try notJudged(a, database, stmt.column(5).integer) orelse try limitNotJudged(a, database, stmt.column(5).integer)) |message| try out.print(a, "    {s}\n", .{message});
    }
    if (try growthLimits(a, database)) |line| try out.print(a, "{s}\n", .{line});
    if (!checked and out.items.len > 0) return std.fmt.allocPrint(a, "{s}\n{s}", .{ emptyOf(n_nothing, n_unrecorded).text(), out.items });
    return out.items;
}

fn testSuiteDbPath(dir: std.testing.TmpDir, name: []const u8) ![:0]u8 {
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    return std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ root, name }, 0);
}

test "a suite counts its growth limits by benchmark" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testSuiteDbPath(dir, "growth.sqlite");
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();
    try std.testing.expectEqual(null, try growthLimits(a, database));
    try database.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES
        \\ (1,1,'kept','bench_workload','verified'),(2,2,'over','bench_workload','finding'),(3,3,'open','bench_workload','verified'),
        \\ (4,4,'half open','bench_workload','verified'),(5,5,'no limit','bench_workload','verified');
        \\INSERT INTO bench_growth_fits(target_id,axis_name,slice_at_json,metric,points,class,max_growth_declared,max_growth_over,max_growth_judged,growth_ruled_out) VALUES
        \\ (1,'size','null','ns',5,'linear','Linear',0,1,NULL),(2,'size','null','ns',5,'quadratic','Linear',1,1,NULL),
        \\ (3,'size','null','ns',5,'linear','Linear',0,0,1.3),(3,'width','null','ns',5,'linear','Linear',0,1,NULL),
        \\ (4,'size','null','ns',5,'linear','Linear',0,0,1.3),(4,'width','null','ns',5,'linear','Linear',0,0,NULL),
        \\ (5,'size','null','ns',5,'linear',NULL,0,1,NULL);
    );
    try std.testing.expectEqualStrings("max_growth: of 4 declared limits, 1 kept, 1 exceeded, 2 NOT JUDGED, of which 1 with growth of n^1.3 or more ruled out", (try growthLimits(a, database)).?);
}

// What a suite did not judge never passes, and what ended it from outside is
// never a fault of the user's program.
test "only a judged target passes, in every report and exit code" {
    var case_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer case_arena.deinit();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testSuiteDbPath(dir, "judged.sqlite");
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();
    // A status of a later release is not one this release may call a pass.
    try database.exec("PRAGMA ignore_check_constraints=ON");
    const statuses = [_][]const u8{ "pending", "running", "skipped", "nothing_to_check", "inconclusive", "error", "finding", "passed_bounded", "verified", "improved" };
    const causes = [_]?[]const u8{ null, "interrupted", "deadline", "signal", "host" };
    const runs = [_][]const u8{ "running", "interrupted", "error", "unheard of", "findings", "completed" };

    var id: i64 = 0;
    for (std.enums.values(Kind)) |kind| for (statuses) |status| for (causes) |cause| {
        id += 1;
        try database.run("INSERT INTO targets(target_id,seq_order,name,kind,status,stopped_by) VALUES (?1,?1,'t' || ?1 || '.',?2,?3,?4)", .{ id, @tagName(kind), status, cause });
    };
    for (runs) |run_status| {
        try database.run("UPDATE run_meta SET status=?1", .{run_status});
        const finished = std.mem.eql(u8, run_status, "completed") or std.mem.eql(u8, run_status, "findings");
        id = 0;
        // The status of the run is the same for each kind: `completed`, where
        // a pass is possible, tries them all.
        const kinds = std.enums.values(Kind);
        for (kinds[0..if (std.mem.eql(u8, run_status, "completed")) kinds.len else 1]) |kind| for (statuses, 0..) |status, status_index| for (causes) |cause| {
            id += 1;
            defer _ = case_arena.reset(.retain_capacity);
            const a = case_arena.allocator();
            const name = try std.fmt.allocPrint(a, "t{d}.", .{id});
            errdefer std.debug.print("{s} {s}, stopped by {s}, in a run that is {s}\n", .{ @tagName(kind), status, cause orelse "nothing", run_status });
            const unrun = status_index < 4 or (cause != null and std.mem.eql(u8, cause.?, "interrupted"));
            const passes = status_index >= 7 and cause == null;
            // Nothing failed, so it exits as a pass does, and is listed as none.
            const nothing = status_index == 3 and cause == null;

            const json = try renderSuiteReport(a, database, path, "app", .{ .format = .json, .target = name });
            const report = (try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{})).object;
            const listed = struct {
                fn count(of: std.json.ObjectMap, key: []const u8) usize {
                    return of.get(key).?.array.items.len;
                }
            }.count;
            try std.testing.expectEqual(@as(usize, @intFromBool(unrun)), listed(report, "not_run"));
            try std.testing.expectEqual(@as(usize, @intFromBool(passes and status_index != 7)), listed(report, "passed"));
            try std.testing.expectEqual(1, listed(report, "not_run") + listed(report, "passed") + listed(report, "repair_queue"));
            const exit = report.get("exit_code").?.integer;
            try std.testing.expectEqual((passes or nothing) and finished, exit == 0);
            try std.testing.expectEqual(nothing, std.mem.eql(u8, report.get("trust").?.string, "none"));
            if (std.mem.eql(u8, run_status, "interrupted")) try std.testing.expectEqual(130, exit);
            if (unrun) try std.testing.expectEqual(0, listed(report, "repair_classes"));
            if (cause != null) for (report.get("repair_classes").?.array.items) |class| try std.testing.expect(!std.mem.eql(u8, class.string, "code_defect"));
            var counted: i64 = 0;
            var counts = report.get("counts").?.object.iterator();
            while (counts.next()) |entry| counted += if (std.mem.eql(u8, entry.key_ptr.*, "total")) 0 else entry.value_ptr.integer;
            try std.testing.expectEqual(1, counted);

            const markdown = try renderSuiteReport(a, database, path, "app", .{ .target = name });
            const item = try std.fmt.allocPrint(a, "- `{s}` (", .{name});
            try std.testing.expect(std.mem.indexOf(u8, markdown, try std.fmt.allocPrint(a, "(exit {d})", .{exit})) != null);
            try std.testing.expectEqual(unrun, std.mem.indexOf(u8, markdown, "\n## Not run\n") != null and std.mem.indexOf(u8, markdown, item) != null);
            try std.testing.expectEqual(passes and status_index != 7, std.mem.indexOf(u8, markdown, "\n## Passed\n") != null);
        };
    }

    // The same in the console and in the views that a recording keeps.
    const footer = try renderInteractiveFooter(case_arena.allocator(), database);
    var lines = std.mem.splitScalar(u8, footer, '\n');
    var not_run: usize = 0;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "  [not run] ")) not_run += 1;
        try std.testing.expect(std.mem.indexOf(u8, line, "[pending]") == null and std.mem.indexOf(u8, line, "[running]") == null);
    }
    var views = try database.prepare(
        \\SELECT (SELECT count(*) FROM v_not_run),
        \\ (SELECT count(*) FROM targets WHERE status='skipped' AND stopped_by IS NOT 'interrupted'),
        \\ (SELECT count(*) FROM v_not_run JOIN v_repair_queue USING(target_id)),
        \\ (SELECT count(*) FROM v_repair_queue JOIN targets t USING(target_id) WHERE t.stopped_by IS NOT NULL AND repair_class='code_defect')
    );
    defer views.finalize();
    _ = try views.step();
    try std.testing.expectEqual(not_run, @as(usize, @intCast(views.column(0).integer + views.column(1).integer)));
    try std.testing.expect(not_run > 0);
    try std.testing.expectEqual(0, views.column(2).integer);
    try std.testing.expectEqual(0, views.column(3).integer);
}

test "a run without a recording to replay says so, and any other empty run has NIL targets" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testSuiteDbPath(dir, "empty.sqlite");
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();
    try database.exec("UPDATE run_meta SET status='completed' WHERE id=1; " ++
        "INSERT INTO targets(target_id,seq_order,name,kind,status,summary_line) VALUES (1,1,'orders','fuzz','nothing_to_check','it declares no recording'); " ++
        "INSERT INTO notes(target_id,severity,code,message) VALUES (1,'info','trace_target','')");
    const recording_words = "No recording to replay";
    const nil_words = "NIL targets to check";
    for (0..3) |step| {
        // Beside another target without an input, and beside one that passed.
        if (step == 1) try database.exec("INSERT INTO targets(target_id,seq_order,name,kind,status,summary_line) VALUES (2,2,'stack','fuzz','nothing_to_check','it declares no example')");
        if (step == 2) try database.exec("UPDATE targets SET status='verified' WHERE target_id=2");
        const report = try renderSuiteReport(a, database, path, "app", .{});
        for ([_][]const u8{ try renderInteractiveFooter(a, database), report }) |said| {
            try std.testing.expectEqual(step == 0, std.mem.indexOf(u8, said, recording_words) != null);
            try std.testing.expectEqual(step == 1, std.mem.indexOf(u8, said, nil_words) != null);
            try std.testing.expect(std.mem.indexOf(u8, said, "it declares no recording") != null);
        }
        try std.testing.expect(std.mem.indexOf(u8, report, "- 1 target(s) had no recording to replay") != null);
        try std.testing.expectEqual(step == 1, std.mem.indexOf(u8, report, "- 1 target(s) had nothing to check") != null);
    }
}

test "a worker that Ctrl-C or another program ended is not a finding" {
    // The console of Windows can end a worker before the suite has heard of it.
    try std.testing.expect(endedByInterrupt(true, windows_interrupt, false));
    try std.testing.expect(endedByInterrupt(true, 1, true));
    try std.testing.expect(!endedByInterrupt(true, 1, false));
    try std.testing.expect(!endedByInterrupt(true, 0, true));
    try std.testing.expect(!endedByInterrupt(true, 0xC0000005, false));
    try std.testing.expect(!endedByInterrupt(false, 1 << 8, true));
    if (!native.windows) {
        try std.testing.expectEqual(.outside, (StreamStats{ .status_bits = @backingInt(std.c.SIG.KILL) }).cause());
        try std.testing.expectEqual(.target, (StreamStats{ .status_bits = @backingInt(std.c.SIG.SEGV) }).cause());
    }

    // Mutants that the deadline left untried give their member that cause, and
    // one that failed by itself does not.
    try std.testing.expectEqual(StopCause.deadline, mutantStop(&.{.{ .slot = 1, .name = "one", .outcome = "Error", .phase = "skipped" }}, 1).?);
    try std.testing.expect(mutantStop(&.{.{ .slot = 1, .name = "one", .outcome = "Error" }}, 1) == null);
    const nothing_tried = [_]MutantRow{.{ .slot = 1, .name = "one", .outcome = "NotTried", .phase = "skipped" }};
    try std.testing.expect(mutantStop(&nothing_tried, 0) == null and untried(&nothing_tried) == 1);

    // Without the column, only the words of an earlier release count.
    const old: SchemaCaps = .{};
    const unused: db.Database = undefined;
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("interrupted", (try stoppedBy(a, unused, old, 1, "error", "Worker terminated with Windows exception 0xC000013A")).?);
    try std.testing.expectEqualStrings("interrupted", (try stoppedBy(a, unused, old, 1, "error", "Interrupted during execution")).?);
    try std.testing.expect(try stoppedBy(a, unused, old, 1, "error", "Worker terminated with Windows exception 0xC0000005") == null);
    try std.testing.expect(try stoppedBy(a, unused, old, 1, "finding", "Interrupted during execution") == null);
}

test "an interrupted suite records what it did not finish" {
    const fixture = std.mem.span(std.c.getenv("ROC_STAR_SUITE_WORKER_FIXTURE") orelse return error.SkipZigTest);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const scratch = try dir.dir.realPathFileAlloc(std.testing.io, ".", a);
    const path = try testSuiteDbPath(dir, "interrupted.sqlite");
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();
    try database.exec("INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'hang','solve','pending'),(2,2,'mutants','model_mutants','pending')");
    const host: Host = .{ .count = probeHostCount, .name = probeHostName, .kind = probeHostKind, .instrumented = false };
    markInterrupted();
    defer @atomicStore(bool, &interrupted, false, .release);
    const member: Member = .{ .id = 1, .name = "hang", .kind = .solve };
    try std.testing.expectEqual(Status.@"error", try superviseMember(a, fixture, scratch, member, &database, .{}, profile.nowNs(), host));
    // No mutant was tried, and none counts as one that failed.
    const rows = [_]MutantRow{.{ .slot = 1, .name = "one", .outcome = "Error", .phase = "skipped" }};
    try std.testing.expectEqual(StopCause.interrupted, mutantStop(&rows, 1).?);
    try std.testing.expectEqualStrings("1 not run", try missing(a, &rows, 1));
    var query = try database.prepare("SELECT stopped_by,(SELECT count(*) FROM v_repair_queue) FROM targets WHERE target_id=1");
    defer query.finalize();
    _ = try query.step();
    try std.testing.expectEqualStrings("interrupted", query.column(0).text);
    try std.testing.expectEqual(0, query.column(1).integer);
}

test "a passing worker that could not be recorded was stopped by the host" {
    const fixture = std.mem.span(std.c.getenv("ROC_STAR_SUITE_WORKER_FIXTURE") orelse return error.SkipZigTest);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const scratch = try dir.dir.realPathFileAlloc(std.testing.io, ".", a);
    const path = try testSuiteDbPath(dir, "full.sqlite");
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();
    // As a disk that is full when the claim arrives.
    try database.exec("INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'pass','solve','pending');" ++
        "CREATE TRIGGER full BEFORE INSERT ON solve_claims BEGIN SELECT RAISE(FAIL,'disk is full'); END");
    const host: Host = .{ .count = probeHostCount, .name = probeHostName, .kind = probeHostKind, .instrumented = false };
    try std.testing.expectEqual(Status.@"error", try superviseMember(a, fixture, scratch, .{ .id = 1, .name = "pass", .kind = .solve }, &database, .{}, profile.nowNs(), host));
    var query = try database.prepare("SELECT coalesce(stopped_by,''),coalesce(summary_line,''),(SELECT count(*) FROM v_repair_queue WHERE repair_class='code_defect') FROM targets");
    defer query.finalize();
    _ = try query.step();
    try std.testing.expectEqualStrings("host", query.column(0).text);
    try std.testing.expect(std.mem.startsWith(u8, query.column(1).text, "Could not record solve_claims"));
    try std.testing.expectEqual(0, query.column(2).integer);
}

test "a failed target says why, and one that did not run never blames its rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testSuiteDbPath(dir, "why.sqlite");
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();
    try database.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status,summary_line) VALUES
        \\ (1,1,'search','model_explore','finding','finding'),(2,2,'claims','solve','finding','finding'),(3,3,'parser','fuzz','finding','[roc crashed] row changed'),
        \\ (4,4,'broken','model_explore','error','roc-star: BadPathName'),(5,5,'fine','fuzz','verified','passed'),(6,6,'gone','bench_workload','error',NULL);
        \\INSERT INTO model_runs(target_id,mode,verdict) VALUES (1,'bfs_search','Violated');
        \\INSERT INTO fuzz_findings(target_id,finding_kind,message,original_bytes) VALUES (3,'roc_crash','roc_crash',3);
        \\INSERT INTO model_rules(target_id,name,rule_kind,verdict,blamed) VALUES
        \\ (1,'reaches two','sometimes','unreached',0),(1,'one lock','always','violated',1),(4,'one lock','always','violated',1);
        \\INSERT INTO solve_claims(target_id,name,query_kind,verdict,conflict_budget) VALUES (2,'fits','prove','Proved',1),(2,'halves','prove','Refuted',1);
    );
    const expected = [_]?[]const u8{ "Rule `one lock` is broken", "Claim `halves` is false", "row changed", "Did not run to the end: bad path name", null, "Did not run to the end, and its worker did not say why" };
    for (expected, 1..) |want, id| {
        const got = try failureReason(a, database, @intCast(id));
        if (want) |text| try std.testing.expectEqualStrings(text, got.?) else try std.testing.expect(got == null);
    }
    // The console and the agent report repeat the recorded sentence as it is.
    try database.exec("UPDATE targets SET failure_reason='Recorded reason ' || target_id WHERE target_id IN (2,3,4)");
    const footer = try renderInteractiveFooter(a, database);
    for ([_][]const u8{ "2", "3", "4" }) |id| {
        try std.testing.expect(std.mem.indexOf(u8, footer, try std.fmt.allocPrint(a, "\n    Recorded reason {s}\n", .{id})) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, footer, "\n    Rule `one lock` is broken\n") != null);
}

test "an input is given as a signed number where its claim reads one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testSuiteDbPath(dir, "signed.sqlite");
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();
    try database.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status,summary_line) VALUES (1,1,'plain','solve','finding','finding'),(2,2,'signed','solve','finding','finding');
        \\INSERT INTO solve_claims(claim_id,target_id,name,query_kind,verdict,conflict_budget) VALUES (1,1,'small','prove','Refuted',1),(2,2,'warm','prove','Refuted',1);
        \\INSERT INTO solve_variables(claim_id,solution_index,var_order,name,sort,width_bits,range_lo,range_hi,value_u64,signed_i64) VALUES
        \\ (1,0,0,'x','number',8,'0','255','200',-56),(2,0,0,'x','number',8,'0','255','200',-56);
        \\INSERT INTO solve_eval_nodes(claim_id,solution_index,node_id,label,op_name,defined,is_fault_origin) VALUES (1,0,0,'less','less',1,0),(2,0,0,'signed less','signed_less',1,0);
    );
    try std.testing.expectEqualStrings("Claim `small` is false for x = 200", (try failureReason(a, database, 1)).?);
    try std.testing.expectEqualStrings("Claim `warm` is false for x = 200 (-56 if signed)", (try failureReason(a, database, 2)).?);
}

test "a worker's reason beats its progress lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testSuiteDbPath(dir, "worker.log");
    defer std.testing.allocator.free(path);
    const cases = [_][2][]const u8{
        .{ "[roc crashed] boom\n[roc-star failed] example five: boom\nroc-star: smaller failing input\n", "example five: boom" },
        .{ "[roc crashed] boom\nroc-star: smaller failing input\n", "[roc crashed] boom" },
        .{ "roc-star: BadPathName\nbye\n", "roc-star: BadPathName" },
        .{ "bench: measuring\n", "bench: measuring" },
    };
    for (cases) |case| {
        try dir.dir.writeFile(std.testing.io, .{ .sub_path = "worker.log", .data = case[0] });
        const file = std.c.fopen(path, "rb") orelse return error.CannotOpen;
        defer _ = std.c.fclose(file);
        const said = workerDiagnostic(a, std.testing.io, path, fileno(file)).?;
        try std.testing.expectEqualStrings(case[1], said.text);
        try std.testing.expectEqual(!std.mem.startsWith(u8, case[1], "roc-star: ") and !std.mem.startsWith(u8, case[1], "bench: "), said.named);
    }
}

test "synthesizeModelCrash parses MSNP breadcrumb and populates crash trace" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try testSuiteDbPath(dir, "crash.sqlite");
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();

    try database.exec("INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (1,1,'bad_model','model_explore','running');");

    var health: quality.Health = .{};
    const st_json = "{\"idx\":3}";
    const ev = "Boom";
    const tr = "Start\nStepOne";
    @memcpy(health.breadcrumb[0..4], "MSNP");
    health.breadcrumb[4] = 2; // step
    std.mem.writeInt(u32, health.breadcrumb[5..9], 2, .little);
    std.mem.writeInt(u32, health.breadcrumb[9..13], st_json.len, .little);
    std.mem.writeInt(u32, health.breadcrumb[13..17], ev.len, .little);
    std.mem.writeInt(u32, health.breadcrumb[17..21], tr.len, .little);
    var off: usize = 21;
    @memcpy(health.breadcrumb[off .. off + st_json.len], st_json);
    off += st_json.len;
    @memcpy(health.breadcrumb[off .. off + ev.len], ev);
    off += ev.len;
    @memcpy(health.breadcrumb[off .. off + tr.len], tr);
    off += tr.len;
    health.breadcrumb_length = off;
    health.breadcrumb_sequence = 4; // even => consistent snapshot

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var state: ingest.State = .{};
    defer state.deinit();

    const summary = (try synthesizeModelCrash(arena.allocator(), &database, &state, 1, &health)).?;
    try std.testing.expectEqualStrings("Crashed during step at depth 2 on Boom", summary);

    const mr = try database.prepare("SELECT mode,verdict,max_depth_reached FROM model_runs WHERE target_id=1");
    defer mr.finalize();
    try std.testing.expectEqual(.row, try mr.step());
    try std.testing.expectEqualStrings("bfs_search", mr.column(0).text);
    try std.testing.expectEqualStrings("Crashed", mr.column(1).text);
    try std.testing.expectEqual(@as(i64, 2), mr.column(2).integer);

    const steps = try database.prepare("SELECT step_idx,trace_purpose,event_name,state_after_json FROM model_trace_steps WHERE target_id=1 ORDER BY step_idx");
    defer steps.finalize();
    var count: usize = 0;
    var saw_crashed = false;
    while (try steps.step() == .row) {
        count += 1;
        try std.testing.expectEqualStrings("crash_trace", steps.column(1).text);
        if (std.mem.eql(u8, steps.column(3).text, "\"<crashed>\"")) saw_crashed = true;
    }
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expect(saw_crashed);

    const wn = try database.prepare("SELECT code,severity FROM worker_notes WHERE target_id=1");
    defer wn.finalize();
    try std.testing.expectEqual(.row, try wn.step());
    try std.testing.expectEqualStrings("model_crash_recovered", wn.column(0).text);
    try std.testing.expectEqualStrings("error", wn.column(1).text);
}

// A tiny worker emits the same frames as dispatchVerification. Slot 9
// deliberately streams a finding before stalling, exercising stop priority.
fn testModelFrames(a: Allocator, script: *std.ArrayList(u8), slot: u64, verdict: []const u8, extent: []const u8, status: u8, terminal: []const u8) !void {
    const body = try std.json.Stringify.valueAlloc(a, .{ .verdict = verdict, .extent = extent }, .{});
    try testMutantFrames(a, script, slot, .model_runs, body, status, terminal);
}

fn testMutantFrames(a: Allocator, script: *std.ArrayList(u8), slot: u64, kind: wire.Tag, body: []const u8, status: u8, terminal: []const u8) !void {
    try script.print(a, "--mutant={d}) printf '", .{slot});
    for ([_]wire.Tag{ kind, .verdict }, [_][]const u8{ body, try std.fmt.allocPrint(a, "{d}", .{status}) }) |tag, payload| {
        var header: [wire.header_size]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], @backingInt(tag), .little);
        std.mem.writeInt(u32, header[4..8], @intCast(payload.len), .little);
        for (header) |byte| try script.print(a, "\\{o:0>3}", .{byte});
        try script.appendSlice(a, payload);
    }
    try script.print(a, "'; {s} ;;\n", .{terminal});
}

test "model mutation worker distinguishes reductions, bounded misses, crashes and per-slot or suite deadlines" {
    if (native.windows) return error.SkipZigTest;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const scratch = try dir.dir.realPathFileAlloc(io, ".", a);
    const path = try testSuiteDbPath(dir, "mutants.sqlite");
    defer std.testing.allocator.free(path);
    var database = try db.Database.create(path);
    defer database.close();

    const exe = try testSuiteDbPath(dir, "mutant-worker");
    defer std.testing.allocator.free(exe);
    {
        var script: std.ArrayList(u8) = .empty;
        try script.appendSlice(a, "#!/bin/sh\nif test \"$2\" = check; then\ncase \"$4\" in\n");
        try testMutantFrames(a, &script, 0, .fuzz_report, "{\"outcome\":\"passed\"}", 0, "d=${6#--report-dir=}; mkdir -p \"$d\" && printf m1 > \"$d/example-0.bin\"; exit 0");
        try testMutantFrames(a, &script, 1, .fuzz_report, "{\"outcome\":\"finding\",\"examples\":[{\"outcome\":\"timeout\",\"finding_kind\":\"timeout\"}]}", 2, "d=${6#--report-dir=}; mkdir -p \"$d\" && printf m1 > \"$d/example-0.bin\"; exit 1");
        try testMutantFrames(a, &script, 2, .fuzz_report, "{\"outcome\":\"finding\",\"examples\":[{\"outcome\":\"failed\",\"finding_kind\":\"assertion\"}]}", 2, "d=${6#--report-dir=}; mkdir -p \"$d\" && printf m2 > \"$d/example-0.bin\"; exit 1");
        try script.appendSlice(a, "esac\nelif test \"$2\" = replay; then\ncase \"$5\" in\n");
        try testMutantFrames(a, &script, 0, .fuzz_report, "{\"outcome\":\"passed\"}", 0, "exit 0");
        try script.appendSlice(a, "esac\nfi\ncase \"$4\" in\n");
        try testModelFrames(a, &script, 0, "Holds", "Exhausted", 0, "exit 0");
        try testModelFrames(a, &script, 1, "PorUnsound", "", 2, "exit 1");
        try testModelFrames(a, &script, 2, "Unreached", "Bounded", 1, "exit 1");
        try testModelFrames(a, &script, 3, "Unreached", "Exhausted", 1, "exit 1");
        try testModelFrames(a, &script, 4, "Violated", "", 2, "exit 1");
        try testModelFrames(a, &script, 5, "Holds", "Exhausted", 0, "exit 0");
        try testModelFrames(a, &script, 6, "Holds", "Bounded", 4, "exit 0");
        try script.appendSlice(a, "--mutant=7) echo '[roc crashed] boom' >&2; exit 1 ;;\n--mutant=8) kill -KILL $$ ;;\n");
        try script.appendSlice(a, "--mutant=9) if test \"$6\" = --time-limit=1000; then echo '[roc-star time limit] used 1000 ms' >&2; exit 1; fi; exec sleep 5 ;;\n");
        try script.appendSlice(a, "esac\n");
        const fd = std.c.open(exe.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c_uint, 0o700));
        try std.testing.expect(fd >= 0);
        defer _ = std.c.close(fd);
        try std.testing.expectEqual(@as(isize, @intCast(script.items.len)), std.c.write(fd, script.items.ptr, script.items.len));
    }
    const Fixture = struct {
        fn count(index: u64) u64 {
            return if (index == 3) 2 else 9;
        }
        fn name(alloc: Allocator, _: u64, slot: u64) []const u8 {
            return std.fmt.allocPrint(alloc, "slot-{d}", .{slot}) catch unreachable;
        }
        fn seconds(index: u64) u64 {
            return if (index == 1) 1 else 10;
        }
    };
    const host: Host = .{ .count = probeHostCount, .name = probeHostName, .kind = probeHostKind, .instrumented = false, .mutant_count = Fixture.count, .mutant_name = Fixture.name, .mutant_seconds = Fixture.seconds };
    for ([_]u64{ 1, 2 }) |index| {
        const member: Member = .{ .id = @intCast(index), .host_index = index, .name = if (index == 1) "local" else "suite", .kind = .model_mutants };
        try database.run("INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (?1,?1,?2,'model_mutants','running')", .{ member.id, member.name });
        const result = try runModelMutants(a, io, exe, scratch, member, &database, .{ .timeout = if (index == 1) null else 2500 }, profile.nowNs(), host);
        try std.testing.expectEqual(Status.@"error", result.status);
        var query = try database.prepare("SELECT outcome FROM mutant_results WHERE target_id=?1 ORDER BY slot");
        defer query.finalize();
        try query.bindInt(1, member.id);
        for ([_][]const u8{ "InvalidReduction", "BoundedMiss", "Killed", "Killed", "Survived", "Inconclusive", "KilledByCrash", "Error", "TimedOut" }) |want| {
            try std.testing.expect(try query.step() == .row);
            try std.testing.expectEqualStrings(want, query.column(0).text);
        }
        try std.testing.expect(try query.step() == .done);
        var summary = try database.prepare("SELECT killed_mutants, crashed_mutants, errored_mutants, seconds_per_mutant FROM mutant_summaries WHERE target_id=?1");
        defer summary.finalize();
        try summary.bindInt(1, member.id);
        try std.testing.expect(try summary.step() == .row);
        try std.testing.expectEqual(3, summary.column(0).integer);
        try std.testing.expectEqual(1, summary.column(1).integer);
        try std.testing.expectEqual(3, summary.column(2).integer);
        try std.testing.expectEqual(@as(i64, @intCast(Fixture.seconds(index))), summary.column(3).integer);
    }
    try database.exec("INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (3,3,'fuzz','fuzz_mutants','running')");
    const fuzz = try runFuzzMutants(a, io, exe, scratch, .{ .id = 3, .host_index = 3, .name = "fuzz", .kind = .fuzz_mutants }, &database, .{}, profile.nowNs(), host);
    try std.testing.expectEqual(Status.verified, fuzz.status);
    var check = try database.prepare("SELECT outcome FROM mutant_results WHERE target_id=3 ORDER BY slot");
    defer check.finalize();
    for ([_][]const u8{ "Killed", "Killed" }) |want| {
        try std.testing.expect(try check.step() == .row);
        try std.testing.expectEqualStrings(want, check.column(0).text);
    }
}

// The supervisor that runs a suite, given `tests/native/suite_worker_fixture.zig`
// as its worker. Build the fixture and name it in ROC_STAR_SUITE_WORKER_FIXTURE;
// ROC_STAR_SUITE_FIXTURE_DB keeps the database, whose recording the machines
// in `tests/trace` check.
test "a supervised worker's stream is recorded in order and its member graded by the first reason that applies" {
    const fixture = std.mem.span(std.c.getenv("ROC_STAR_SUITE_WORKER_FIXTURE") orelse return error.SkipZigTest);
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scratch = try dir.dir.realPathFileAlloc(std.testing.io, ".", a);
    const path = if (std.c.getenv("ROC_STAR_SUITE_FIXTURE_DB")) |kept| try a.dupeSentinel(u8, std.mem.span(kept), 0) else try std.fmt.allocPrintSentinel(a, "{s}/stream.sqlite", .{scratch}, 0);
    var database = try db.Database.create(path);
    defer database.close();

    const Case = struct { name: []const u8, status: Status, reason: Reason, timeout: ?u64 = null, stopped_by: ?StopCause = null };
    const cases = [_]Case{
        .{ .name = "pass", .status = .verified, .reason = .verdict },
        .{ .name = "finding", .status = .finding, .reason = .verdict },
        // A worker that contradicts its verdict, repeats it or sends none broke
        // its protocol: the member is an error, never a pass or a finding.
        .{ .name = "passing-verdict-then-exit-3", .status = .@"error", .reason = .verdict_exit_mismatch },
        .{ .name = "two-verdicts", .status = .@"error", .reason = .record_error, .stopped_by = .host },
        .{ .name = "no-verdict-exit-0", .status = .@"error", .reason = .no_verdict },
        .{ .name = "finding-verdict-then-exit-0", .status = .@"error", .reason = .verdict_exit_mismatch },
        // It named no failure: on Windows `taskkill` ends with exit status 1
        // (`outside`), while on POSIX an unadorned `exit(1)` has unknown cause.
        .{ .name = "no-verdict-exit-1", .status = .@"error", .reason = .exit_code, .stopped_by = if (native.windows) .signal else null },
        .{ .name = "truncated", .status = .@"error", .reason = .truncated_frame },
        .{ .name = "invalid-tag", .status = .@"error", .reason = .host_error, .stopped_by = .host },
        .{ .name = "too-large", .status = .@"error", .reason = .host_error, .stopped_by = .host },
        .{ .name = "unknown-claim", .status = .@"error", .reason = .record_error, .stopped_by = .host },
        .{ .name = "missing-witness", .status = .@"error", .reason = .record_error, .stopped_by = .host },
        .{ .name = "unsent-goal-witness", .status = .@"error", .reason = .record_error, .stopped_by = .host },
        .{ .name = "witness-then-example", .status = .verified, .reason = .verdict },
        .{ .name = "bad-json", .status = .@"error", .reason = .record_error, .stopped_by = .host },
        .{ .name = "crash", .status = .@"error", .reason = .signaled },
        .{ .name = "hang", .status = .@"error", .reason = .deadline, .timeout = 600, .stopped_by = .deadline },
        .{ .name = "flood", .status = .@"error", .reason = .deadline, .timeout = 600, .stopped_by = .deadline },
    };
    const host: Host = .{ .count = probeHostCount, .name = probeHostName, .kind = probeHostKind, .instrumented = false };
    recording.start(database, .frames, .{ .app = "suite_worker_fixture" });
    defer recording = .{};
    recording.suite = recording.begin(.host, "suite", null, .{ .members = cases.len });
    var exit: u8 = 0;
    for (cases, 1..) |case, id| {
        try database.run("INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES (?1,?1,?2,'solve','pending')", .{ id, case.name });
        const status = try superviseMember(a, fixture, scratch, .{ .id = @intCast(id), .name = case.name, .kind = .solve }, &database, .{ .timeout = case.timeout }, profile.nowNs(), host);
        try std.testing.expectEqual(case.status, status);
        exit = @max(exit, status.exitCode());
    }
    recording.end(.host, "suite", recording.suite.?, .{ .status = "error", .exit_code = exit });
    recording.finish(.{ .ending = "exit", .exit_code = exit, .reason = "error" });
    try std.testing.expectEqual(@as(u8, 2), exit);

    // Every member's grade is on its `member` record, with the reason for it.
    var graded = try database.prepare(
        \\SELECT t.name, e.payload ->> 'status', e.payload ->> 'reason', t.status, t.stopped_by
        \\FROM targets t JOIN trace b ON b.target_id = t.target_id AND b.name = 'member' AND b.phase = 'begin'
        \\JOIN trace e ON e.span = b.seq AND e.phase = 'end' ORDER BY t.target_id
    );
    defer graded.finalize();
    for (cases) |case| {
        try std.testing.expectEqual(.row, try graded.step());
        try std.testing.expectEqualStrings(case.name, graded.column(0).text);
        try std.testing.expectEqualStrings(@tagName(case.status), graded.column(1).text);
        try std.testing.expectEqualStrings(@tagName(case.reason), graded.column(2).text);
        try std.testing.expectEqualStrings(@tagName(case.status), graded.column(3).text);
        // What the host could not record or read is never blamed on the program.
        const cause = graded.column(4);
        try std.testing.expectEqualStrings(if (case.stopped_by) |by| @tagName(by) else "", if (cause == .text) cause.text else "");
    }
    try std.testing.expectEqual(.done, try graded.step());

    // One sequence without a gap, ending in `run.end`.
    var whole = try database.prepare("SELECT count(*) = max(seq), (SELECT name FROM trace ORDER BY seq DESC LIMIT 1), count(*) FILTER (WHERE phase = 'begin') = count(*) FILTER (WHERE phase = 'end') FROM trace");
    defer whole.finalize();
    try std.testing.expectEqual(.row, try whole.step());
    try std.testing.expectEqual(@as(i64, 1), whole.column(0).integer);
    try std.testing.expectEqualStrings("run.end", whole.column(1).text);
    try std.testing.expectEqual(@as(i64, 1), whole.column(2).integer);

    // What stopped or refused each worker is a value on its records.
    var facts = try database.prepare(
        \\SELECT group_concat(t.name || ':' || r.name || ':' || coalesce(r.payload ->> 'error', r.payload ->> 'reason', r.payload ->> 'pending_bytes'), ' ' ORDER BY r.seq)
        \\FROM trace r JOIN targets t USING (target_id)
        \\WHERE ((r.name = 'frame' AND r.payload ->> 'accepted' = 0) OR r.name IN ('stream.invalid', 'worker.stop')
        \\   OR (r.name = 'stream.end' AND r.payload ->> 'truncated' = 1) OR (r.name = 'worker' AND r.payload ->> 'error' IS NOT NULL))
        \\  AND NOT (t.name = 'flood' AND r.name = 'stream.end')
    );
    defer facts.finalize();
    try std.testing.expectEqual(.row, try facts.step());
    // A refused frame stays in the buffer with whatever followed it, so the
    // stream also counts as truncated.
    try std.testing.expectEqualStrings("two-verdicts:frame:DuplicateVerdict two-verdicts:worker.stop:record_error two-verdicts:stream.end:9" ++
        " truncated:stream.end:5 invalid-tag:stream.invalid:InvalidTelemetryTag invalid-tag:worker:InvalidTelemetryTag" ++
        " too-large:stream.invalid:TelemetryTooLarge too-large:worker:TelemetryTooLarge" ++
        " unknown-claim:frame:UnknownClaimIndex unknown-claim:worker.stop:record_error unknown-claim:stream.end:107" ++
        " missing-witness:frame:MissingExampleWitness missing-witness:worker.stop:record_error missing-witness:stream.end:145" ++
        " unsent-goal-witness:frame:UnsentWitness unsent-goal-witness:worker.stop:record_error unsent-goal-witness:stream.end:166" ++
        " bad-json:frame:SyntaxError bad-json:worker.stop:record_error bad-json:stream.end:16" ++
        " hang:worker.stop:deadline flood:worker.stop:deadline", facts.column(0).text);

    // On POSIX, SIGKILL can interrupt `flood` mid-frame (1..47 bytes of its
    // 48-byte `worker_note` frame) before the pipe drains to EOF; on Windows
    // the pipe is not drained so `truncated` is always 0.
    var flood_end = try database.prepare("SELECT r.payload ->> 'truncated', r.payload ->> 'pending_bytes' FROM trace r JOIN targets t USING (target_id) WHERE r.name = 'stream.end' AND t.name = 'flood'");
    defer flood_end.finalize();
    try std.testing.expectEqual(.row, try flood_end.step());
    const flood_truncated = flood_end.column(0).integer;
    const flood_pending = flood_end.column(1).integer;
    if (native.windows) {
        try std.testing.expectEqual(@as(i64, 0), flood_truncated);
    } else {
        try std.testing.expect(flood_truncated == 0 or (flood_truncated == 1 and flood_pending > 0 and flood_pending < 48));
    }

    // A worker stopped on Windows is not drained: the stop says what was left in the pipe.
    var unread = try database.prepare("SELECT r.payload ->> 'unread_bytes' FROM trace r JOIN targets t USING (target_id) WHERE r.name = 'worker.stop' AND t.name = 'flood'");
    defer unread.finalize();
    try std.testing.expectEqual(.row, try unread.step());
    try std.testing.expectEqual(native.windows, unread.column(0) == .integer);
}

test "mutant classifier requires coherent telemetry and prioritizes infrastructure stops" {
    var cap = MutantCapture{ .a = std.testing.allocator, .verdict = 2, .model_verdict = "Violated", .fuzz_outcome = "finding", .fuzz_finding_kind = "roc_crash" };
    const exit1: i32 = if (native.windows) 1 else 1 << 8;
    const exit2: i32 = if (native.windows) 2 else 2 << 8;
    const finding = StreamStats{ .status_bits = exit1 };
    try std.testing.expectEqual(MutationOutcome.KilledByCrash, fuzzOutcome(finding, &cap));
    cap.fuzz_finding_kind = "native_crash";
    cap.fuzz_signal = if (native.windows) 9 else @backingInt(std.c.SIG.KILL);
    try std.testing.expectEqual(MutationOutcome.Error, fuzzOutcome(finding, &cap));
    cap.fuzz_signal = if (native.windows) @backingInt(std.c.SIG.SEGV) else @backingInt(std.c.SIG.SEGV);
    try std.testing.expectEqual(MutationOutcome.KilledByCrash, fuzzOutcome(finding, &cap));
    cap.fuzz_finding_kind = "infrastructure_error";
    try std.testing.expectEqual(MutationOutcome.Error, fuzzOutcome(finding, &cap));
    cap.fuzz_finding_kind = "timeout";
    try std.testing.expectEqual(MutationOutcome.Killed, fuzzOutcome(finding, &cap));
    // A search may have found an input that is slow without the mutant too.
    try std.testing.expect(ranOutOfTime(fuzzOutcome(finding, &cap), &cap));
    cap.fuzz_finding_kind = "assertion";
    try std.testing.expect(!ranOutOfTime(fuzzOutcome(finding, &cap), &cap));
    // The clock of the suite is no evidence, nor is a check without an example.
    try std.testing.expectEqual(MutationOutcome.TimedOut, fuzzOutcome(.{ .status_bits = exit1, .timed_out = true }, &cap));
    const silent = MutantCapture{ .a = std.testing.allocator };
    try std.testing.expectEqual(MutationOutcome.TimedOut, modelOutcome(.{ .status_bits = exit1, .diagnostic = quality.time_limit.mark ++ "used" }, &silent));
    try std.testing.expectEqual(MutationOutcome.Inconclusive, modelOutcome(.{ .status_bits = exit1, .diagnostic = quality.time_limit.held_mark ++ "after" }, &silent));
    const none = MutantCapture{ .a = std.testing.allocator, .verdict = 6, .fuzz_outcome = "nothing_to_check" };
    try std.testing.expectEqual(MutationOutcome.NotTried, fuzzOutcome(.{}, &none));
    for ([_]StreamStats{ .{ .status_bits = exit1, .stopped = "Interrupted", .diagnostic = "[roc crashed] boom" }, .{ .status_bits = exit1, .truncated_frame = true }, .{ .status_bits = exit1, .record_error = "failed" }, .{} }) |stats| {
        try std.testing.expectEqual(MutationOutcome.Error, modelOutcome(stats, &cap));
        try std.testing.expectEqual(MutationOutcome.Error, fuzzOutcome(stats, &cap));
    }
    cap.model_verdict = "KeyCollision";
    cap.verdict = 3;
    try std.testing.expectEqual(MutationOutcome.InvalidReduction, modelOutcome(.{ .status_bits = exit2 }, &cap));
}

test "MutantCapture summarizes model and fuzz telemetry frames without colliding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cap = MutantCapture{ .a = a };

    const raw_witness = "mut_witness";
    try cap.onFrame(.fuzz_witness, raw_witness);
    try cap.onFrame(.model_runs, "{\"verdict\":\"Violated\",\"extent\":\"Counterexample\",\"total_states\":9,\"total_steps\":12,\"max_depth_reached\":3}");
    try cap.onFrame(.model_rules, "{\"name\":\"invariant_x\",\"blamed\":1,\"verdict\":\"violated\",\"shortest_trace_id\":4}");
    try cap.onFrame(.model_trace_steps, "{\"trace_id\":4,\"step_idx\":0,\"event_name\":null}");
    try cap.onFrame(.model_trace_steps, "{\"trace_id\":4,\"step_idx\":1,\"event_name\":\"Send\"}");
    try cap.onFrame(.model_trace_steps, "{\"trace_id\":4,\"step_idx\":2,\"event_name\":\"Drop\"}");
    try cap.onFrame(.verdict, "2");

    try std.testing.expectEqual(@as(?u8, 2), cap.verdict);
    try std.testing.expectEqualStrings("Violated", cap.model_verdict.?);
    try std.testing.expectEqual(@as(usize, 1), cap.blamed_rules.items.len);
    const tr = try cap.formatTraceText(cap.blamed_trace_id);
    try std.testing.expectEqual(@as(?i64, 2), tr.len);
    try std.testing.expectEqualStrings("[Send, Drop]", tr.text.?);
}

test "renderSuiteReport handles both roc-star-db/1 and roc-star-db/2 databases under query_only" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Minimal roc-star-db/1 database (lacks worker_notes, mutant_*, v2 solve/model columns, and v2 views).
    const v1_path = try testSuiteDbPath(dir, "legacy_v1.sqlite");
    defer std.testing.allocator.free(v1_path);
    {
        const sqlite = @import("sqlite/bindings.zig");
        const f = try std.Io.Dir.cwd().createFile(std.testing.io, v1_path, .{ .truncate = true });
        f.close(std.testing.io);
        var raw_handle: ?*sqlite.Db = null;
        try std.testing.expectEqual(sqlite.ok, sqlite.sqlite3_open_v2(v1_path, &raw_handle, sqlite.open_readwrite, null));
        defer _ = sqlite.sqlite3_close_v2(raw_handle.?);
        const v1_ddl: [:0]const u8 =
            \\CREATE TABLE run_meta (id INTEGER PRIMARY KEY CHECK (id = 1), schema_version TEXT NOT NULL, status TEXT NOT NULL, command TEXT NOT NULL, executable TEXT, instrumented INTEGER, headline_metric TEXT NOT NULL, counter_backend TEXT NOT NULL);
            \\INSERT INTO run_meta VALUES (1, 'roc-star-db/1', 'findings', 'suite', './old-suite', 0, 'ns', 'none');
            \\CREATE TABLE targets (target_id INTEGER PRIMARY KEY, seq_order INTEGER NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL, module_hint TEXT, status TEXT NOT NULL, trust_level TEXT, summary_line TEXT, started_ms INTEGER, duration_ms INTEGER, config_json TEXT, validity_json TEXT);
            \\INSERT INTO targets VALUES (1, 1, 'old_model', 'model_explore', 'ModA', 'finding', 'full', 'violated', 0, 12, NULL, NULL);
            \\INSERT INTO targets VALUES (2, 2, 'old_solve', 'solve', 'ModB', 'verified', 'full', 'proved', 12, 8, NULL, NULL);
            \\CREATE TABLE notes (note_id INTEGER PRIMARY KEY, target_id INTEGER, severity TEXT NOT NULL, code TEXT NOT NULL, message TEXT NOT NULL);
            \\INSERT INTO notes VALUES (1, NULL, 'caveat', 'no_pmu', 'PMU unavailable');
            \\CREATE TABLE witnesses (witness_id INTEGER PRIMARY KEY, sha256 TEXT NOT NULL UNIQUE, byte_len INTEGER NOT NULL, raw_bytes BLOB NOT NULL, shown_text TEXT);
            \\CREATE TABLE model_runs (target_id INTEGER PRIMARY KEY, mode TEXT NOT NULL, verdict TEXT NOT NULL, extent TEXT, depth_limit, max_depth_reached INTEGER, total_states INTEGER, total_steps INTEGER, verify_mode TEXT, blame_mode TEXT, outside_rejects INTEGER, trace_len_p50 REAL, trace_len_max INTEGER, paired_target_id INTEGER);
            \\INSERT INTO model_runs VALUES (1, 'bfs_search', 'Violated', 'Counterexample', 10, 2, 5, 6, 'all', 'FirstRule', 0, NULL, NULL, NULL);
            \\CREATE TABLE model_rules (rule_id INTEGER PRIMARY KEY, target_id INTEGER NOT NULL, name TEXT NOT NULL, rule_kind TEXT NOT NULL, verdict TEXT NOT NULL, hit_count INTEGER, blamed INTEGER NOT NULL, shortest_trace_id INTEGER);
            \\INSERT INTO model_rules VALUES (1, 1, 'no_overflow', 'always', 'violated', 1, 1, 1);
            \\CREATE TABLE model_events (target_id INTEGER NOT NULL, event_name TEXT NOT NULL, times_enabled INTEGER NOT NULL, times_taken INTEGER NOT NULL, times_disabled INTEGER NOT NULL, self_loops INTEGER NOT NULL, rules_violated_json TEXT NOT NULL, rules_reached_json TEXT NOT NULL, PRIMARY KEY (target_id, event_name));
            \\INSERT INTO model_events VALUES (1, 'NeverRun', 0, 0, 5, 0, '[]', '[]');
            \\CREATE TABLE model_trace_steps (trace_id INTEGER NOT NULL, target_id INTEGER NOT NULL, trace_purpose TEXT NOT NULL, rule_name TEXT NOT NULL, step_idx INTEGER NOT NULL, event_name TEXT, state_before_json TEXT NOT NULL, state_after_json TEXT NOT NULL, diff_json TEXT NOT NULL, enabled_events_json TEXT NOT NULL, disabled_events_json TEXT NOT NULL, rules_triggered_json TEXT NOT NULL, PRIMARY KEY (trace_id, step_idx));
            \\INSERT INTO model_trace_steps VALUES (1, 1, 'counterexample', 'no_overflow', 0, NULL, '{}', '{"x":0}', '{}', '["Bump"]', '[]', '[]');
            \\INSERT INTO model_trace_steps VALUES (1, 1, 'counterexample', 'no_overflow', 1, 'Bump', '{"x":0}', '{"x":99}', '{"x":["0","99"]}', '[]', '[]', '["no_overflow"]');
            \\CREATE TABLE solve_claims (claim_id INTEGER PRIMARY KEY, target_id INTEGER NOT NULL, name TEXT NOT NULL, query_kind TEXT NOT NULL, verdict TEXT NOT NULL, wall_ns INTEGER, free_variables INTEGER, input_bits INTEGER, solver_variables INTEGER, clauses INTEGER, conflicts INTEGER, conflict_budget NOT NULL, decisions INTEGER, propagations INTEGER, restarts INTEGER, assumptions_json TEXT, error_message TEXT);
            \\INSERT INTO solve_claims VALUES (1, 2, 'safe', 'prove', 'Proved', 500000, 1, 8, 20, 40, 2, 1000, 3, 20, 0, NULL, NULL);
            \\CREATE TABLE solve_blast_ops (claim_id INTEGER NOT NULL, op_name TEXT NOT NULL, width_bits INTEGER NOT NULL, op_count INTEGER NOT NULL, clauses_added INTEGER NOT NULL);
            \\CREATE TABLE solve_eval_nodes (claim_id INTEGER NOT NULL, solution_index INTEGER NOT NULL, node_id INTEGER NOT NULL, parent_node_id INTEGER, label TEXT NOT NULL, op_name TEXT NOT NULL, width_bits INTEGER, value_u64 TEXT, signed_i64 INTEGER, defined INTEGER NOT NULL, claim_holds INTEGER, is_fault_origin INTEGER NOT NULL);
            \\CREATE TABLE solve_variables (claim_id INTEGER NOT NULL, solution_index INTEGER NOT NULL, var_order INTEGER NOT NULL, name TEXT NOT NULL, sort TEXT NOT NULL, width_bits INTEGER NOT NULL, range_lo TEXT, range_hi TEXT, value_u64 TEXT, signed_i64 INTEGER, near_proposal_u64 TEXT, boundary_tag TEXT);
        ;
        try std.testing.expectEqual(sqlite.ok, sqlite.sqlite3_exec(raw_handle.?, v1_ddl, null, null, null));
    }
    {
        var v1_ro = try db.Database.openReadOnly(v1_path);
        defer v1_ro.close();
        const v1_md = try renderSuiteReport(a, v1_ro, v1_path, "TARGET", .{ .command = "report", .format = .md });
        try std.testing.expect(std.mem.indexOf(u8, v1_md, "schema: roc-star-db/1") != null);
        try std.testing.expect(std.mem.indexOf(u8, v1_md, "old_model (model_explore): Violated") != null);
        try std.testing.expect(std.mem.indexOf(u8, v1_md, "expect Model.replay(your_machine, [Bump]).verdict == Completed") != null);
        try std.testing.expect(std.mem.indexOf(u8, v1_md, "dead events (never enabled): `NeverRun`") != null);
        try std.testing.expect(std.mem.indexOf(u8, v1_md, "`old_solve` (solve): proved") != null);
    }

    // 2. Full roc-star-db/2 database with solve vacuity/core/certified, model lasso, mutants, fuzz 3-way, and bench sentinel_drift.
    const v2_path = try testSuiteDbPath(dir, "suite_v2.sqlite");
    defer std.testing.allocator.free(v2_path);
    {
        var v2 = try db.Database.create(v2_path);
        defer v2.close();
        try v2.exec(
            \\UPDATE run_meta SET status='findings', executable='./new-suite', instrumented=1 WHERE id=1;
            \\INSERT INTO targets(target_id,seq_order,name,kind,status,trust_level,summary_line,validity_json) VALUES
            \\ (1,1,'protocol_spec','solve','finding','full','Vacuous',NULL),
            \\ (2,2,'retry_link','model_explore','finding','caveat','Unfulfilled',NULL),
            \\ (3,3,'retry_mutants','model_mutants','finding','full','1/2 killed',NULL),
            \\ (4,4,'decode_fuzz','fuzz','inconclusive','caveat','high rejections',NULL),
            \\ (5,5,'fast_bench','bench_workload','verified','caveat','drift','{"machine_busy":false,"sentinel_drift":0.12}');
            \\INSERT INTO solve_claims(claim_id,target_id,name,query_kind,verdict,clauses,conflicts,conflict_budget,certified,proof_steps,unsat_core_json,dropped_hypotheses_json,vacuous,expect_mode) VALUES
            \\ (1,1,'vacuous_rule','prove_when','Vacuous',100,8,1000,1,42,'["lo <= hi","lo > 10"]','["unused_h"]',1,'Satisfiable');
            \\INSERT INTO model_runs(target_id,mode,verdict,extent,total_states,total_steps,cycle_start_step,por_disabled_reason) VALUES
            \\ (2,'bfs_search','Unfulfilled','Exhausted',5,9,2,'liveness');
            \\INSERT INTO model_trace_steps(trace_id,target_id,trace_purpose,rule_name,step_idx,event_name,state_before_json,state_after_json,diff_json,enabled_events_json,disabled_events_json,rules_triggered_json) VALUES
            \\ (1,2,'lasso_stem','deliver',0,NULL,'{}','"Idle"','{}','[]','[]','[]'),
            \\ (1,2,'lasso_stem','deliver',1,'Send','"Idle"','"Sent"','{}','[]','[]','[]'),
            \\ (1,2,'lasso_cycle','deliver',2,'Drop','"Sent"','"Sent"','{}','[]','[]','["deliver"]');
            \\INSERT INTO mutant_summaries(target_id,mode,baseline_ok,baseline_status,total_mutants,killed_mutants,survived_mutants,crashed_mutants,errored_mutants,mutation_score_pct,paired_target_id) VALUES
            \\ (3,'model_mutants',1,'Holds',2,1,1,0,0,50.0,2);
            \\INSERT INTO mutant_results(mutant_id,target_id,slot,name,outcome,kill_kind,primary_rule,phase,witness_text) VALUES
            \\ (1,3,1,'skip_ack','Killed','Violated','deliver','model','[Send, Drop]'),
            \\ (2,3,2,'weak_guard','Survived',NULL,NULL,'model',NULL);
            \\INSERT INTO fuzz_progress_ticks(target_id,tick_idx,elapsed_ms,attempted,accepted,decode_rejected,property_rejected,cov_edges,goals_reached) VALUES
            \\ (4,0,500,100,2,88,10,12,0);
        );
        try v2.finish();
    }
    {
        var v2_ro = try db.Database.openReadOnly(v2_path);
        defer v2_ro.close();
        const v2_md = try renderSuiteReport(a, v2_ro, v2_path, "TARGET", .{ .command = "suite", .format = .md });
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "schema: roc-star-db/2") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "[LRAT-certified: 42 steps]") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "unsat_core: `[\"lo <= hi\",\"lo > 10\"]`") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "dropped_hypotheses: `[\"unused_h\"]`") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "stem: [Send] | cycle: [Drop] (loops back to step 2)") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "mutant #2 `weak_guard`: **Survived**") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "decode_rejected=88, property_rejected=10") != null);
        try std.testing.expect(std.mem.indexOf(u8, v2_md, "sentinel_drift=12.0%") != null);

        const v2_json = try renderSuiteReport(a, v2_ro, v2_path, "TARGET", .{ .command = "report", .format = .json, .target = "retry_mutants" });
        const parsed = try std.json.parseFromSlice(std.json.Value, a, v2_json, .{});
        try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("counts").?.object.get("total").?.integer);
    }
}

test "parse accepts --certify and report enriches Passed, Limits, JSON assurance, and interactive footer" {
    // 1. CLI option parsing for --certify.
    var arg0 = "TARGET".*;
    var arg1 = "suite".*;
    var arg2 = "--certify".*;
    var argv = [_][*:0]u8{ &arg0, &arg1, &arg2 };
    const parsed_opts = try parse(argv.len, &argv);
    try std.testing.expect(parsed_opts.certify);

    // 2. Assurance-enriched Passed lines, Limits counts, JSON assurance, and interactive footer.
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const path = try testSuiteDbPath(dir, "assurance.sqlite");
    defer std.testing.allocator.free(path);
    {
        var writer = try db.Database.create(path);
        defer writer.close();
        try writer.exec(
            \\UPDATE run_meta SET status='completed', executable='./suite', instrumented=1 WHERE id=1;
            \\INSERT INTO targets(target_id,seq_order,name,kind,status,trust_level,summary_line) VALUES
            \\  (1,1,'checked_solve','solve','verified','full','verified'),
            \\  (2,2,'checked_fuzz','fuzz','verified','full','verified'),
            \\  (3,3,'standalone_solve','solve','verified','full','verified'),
            \\  (4,4,'approx_model','model_explore','verified','full','verified'),
            \\  (5,5,'redundant_solve','solve','verified','caveat','verified'),
            \\  (6,6,'sym_bad_proof','model_explore','error','degraded','InvalidProof');
            \\INSERT INTO solve_claims(claim_id,target_id,name,query_kind,verdict,conflicts,conflict_budget,certified,certify_requested,vacuity_status,necessity_status) VALUES
            \\  (1,1,'c1','prove_when','Proved',40,1000,1,1,'checked_witnessed','necessary'),
            \\  (2,3,'c2','prove','Proved',5,1000,0,0,'ignored','not_checked'),
            \\  (3,5,'c3','prove_when','Proved',2,1000,1,1,'checked_witnessed','redundant'),
            \\  (4,6,'c4','prove','InvalidProof',1,1000,0,1,'not_applicable','not_checked');
            \\INSERT INTO model_runs(target_id,mode,verdict,extent,total_states,verify_mode,dedup_mode,por_mode) VALUES
            \\  (4,'bfs_search','Holds','Exhausted',50,'NewStates','Fingerprint128','disabled'),
            \\  (6,'symbolic_inductive','Problem','Counterexample',NULL,NULL,NULL,NULL);
            \\INSERT INTO worker_notes(target_id,severity,code,trust_level,message) VALUES
            \\  (5,'caveat','solve_redundant_given','caveat','Unused premise');
            \\INSERT INTO evidence_links(from_target_id,to_target_id,link_kind) VALUES
            \\  (1,2,'solve_to_fuzz');
        );
        try writer.finish();
    }

    var ro = try db.Database.openReadOnly(path);
    defer ro.close();

    const md = try renderSuiteReport(a, ro, path, "TARGET", .{ .command = "suite", .format = .md });
    // Passed line uses evidence_summary rather than bare ": verified".
    try std.testing.expect(std.mem.indexOf(u8, md, "- `checked_solve` (solve): 1/1 proved · LRAT certified · vacuity witnessed · premises necessary · paired fuzz passed · 4% budget") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "- `checked_solve` (solve): verified\n") == null);
    // Limits includes uncertified, vacuity: Ignore, standalone, Fingerprint128, and NewStates counts.
    try std.testing.expect(std.mem.indexOf(u8, md, "uncertified claim(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "vacuity: Ignore") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "standalone `solve` target(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "`Fingerprint128`") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "`verify: NewStates`") != null);
    // Findings classifies solve_redundant_given as spec_or_invariant_defect and symbolic model InvalidProof as platform_defect.
    try std.testing.expect(std.mem.indexOf(u8, md, "[spec_or_invariant_defect] redundant_solve (solve)") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "[platform_defect] sym_bad_proof (model_explore)") != null);

    // JSON includes top-level assurance and per-target assurance object.
    const js = try renderSuiteReport(a, ro, path, "TARGET", .{ .command = "report", .format = .json });
    const parsed = try std.json.parseFromSlice(std.json.Value, a, js, .{});
    const top_assurance = parsed.value.object.get("assurance").?.object;
    try std.testing.expectEqual(@as(i64, 1), top_assurance.get("vacuity_ignored_claims").?.integer);
    try std.testing.expectEqual(@as(i64, 1), top_assurance.get("fingerprint128_models").?.integer);
    try std.testing.expectEqual(@as(i64, 1), top_assurance.get("new_states_models").?.integer);
    const passed_arr = parsed.value.object.get("passed").?.array.items;
    try std.testing.expect(passed_arr.len > 0);
    const first_assurance = passed_arr[0].object.get("assurance").?.object;
    try std.testing.expect(first_assurance.get("evidence_summary").?.string.len > 0);

    // Interactive footer lists compact per-target verdict + evidence_summary.
    const footer = try renderInteractiveFooter(a, ro);
    try std.testing.expect(std.mem.indexOf(u8, footer, "[verified] solve checked_solve: 1/1 proved · LRAT certified") != null);
    try std.testing.expect(std.mem.indexOf(u8, footer, "[verified/caveat] solve redundant_solve:") != null);
}

test "Skipped, mixed and incomplete evidence remains visible in SQL, footer, Markdown and JSON" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try testSuiteDbPath(dir, "limits.sqlite");
    defer std.testing.allocator.free(path);
    {
        var writer = try db.Database.create(path);
        defer writer.close();
        try writer.exec(
            \\UPDATE run_meta SET status='completed', executable='./suite', instrumented=1 WHERE id=1;
            \\INSERT INTO targets(target_id,seq_order,name,kind,status,trust_level) VALUES
            \\ (1,1,'budget','solve','verified','caveat'),(2,2,'mixed','solve','finding','caveat'),
            \\ (3,3,'partial','solve','inconclusive','caveat'),(4,4,'reduced','model_explore','inconclusive','caveat'),
            \\ (5,5,'mutants','model_mutants','error','degraded');
            \\INSERT INTO solve_claims(target_id,name,query_kind,verdict,conflict_budget,vacuous,vacuity_status,necessity_status) VALUES
            \\ (1,'hard','prove_when','Proved',15,0,'checked_witnessed','budget_skipped'),
            \\ (2,'one','prove_when','Proved',10,0,'checked_witnessed','not_checked'),
            \\ (2,'two','prove_when','Vacuous',10,1,'vacuous','not_checked'),
            \\ (3,'cap','prove','Incomplete',10,0,'incomplete','not_checked');
            \\INSERT INTO worker_notes(target_id,code,message) VALUES (1,'solve_enumeration_limit','limit');
            \\INSERT INTO notes(target_id,severity,code,message) VALUES (2,'caveat','solve_conditional_bridge','conditional');
            \\INSERT INTO model_runs(target_id,mode,verdict,extent) VALUES (4,'bfs_search','Holds','Conditional');
            \\INSERT INTO mutant_summaries(target_id,mode,baseline_ok,total_mutants,killed_mutants,survived_mutants)
            \\ VALUES (5,'model_mutants',1,3,0,0);
            \\INSERT INTO mutant_results(target_id,slot,name,outcome) VALUES
            \\ (5,1,'slow','TimedOut'),(5,2,'bad','InvalidReduction'),(5,3,'late','BoundedMiss');
        );
        try writer.finish();
    }
    var ro = try db.Database.openReadOnly(path);
    defer ro.close();
    const footer = try renderInteractiveFooter(a, ro);
    for ([_][]const u8{ "necessity budget skipped", "vacuous · vacuity checked 1/2", "vacuity incomplete", "Conditional", "1 timed out", "1 invalid reductions", "1 bounded misses", "conditional bridge", "enumeration limit reached" }) |label| {
        try std.testing.expect(std.mem.indexOf(u8, footer, label) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, footer, "premises necessary") == null);
    const md = try renderSuiteReport(a, ro, path, "TARGET", .{ .command = "suite", .format = .md });
    try std.testing.expect(std.mem.indexOf(u8, md, "skipped premise necessity") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "incomplete premise checks") != null);
    const json = try renderSuiteReport(a, ro, path, "TARGET", .{ .command = "suite", .format = .json });
    const data = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const summary = data.object.get("assurance").?.object;
    for ([_][]const u8{ "necessity_skipped_claims", "vacuity_incomplete_claims", "conditional_models" }) |key| {
        try std.testing.expectEqual(@as(i64, 1), summary.get(key).?.integer);
    }
}

test "uncheckable growth limit stays a spec defect in reports even when instrumented or noisy" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try testSuiteDbPath(dir, "busy-uncheckable.sqlite");
    defer std.testing.allocator.free(path);
    {
        var writer = try db.Database.create(path);
        defer writer.close();
        try writer.exec(
            \\UPDATE run_meta SET status='findings', executable='./suite', instrumented=1 WHERE id=1;
            \\INSERT INTO targets(target_id,seq_order,name,kind,status,trust_level,validity_json) VALUES
            \\ (1,1,'too few sizes','bench_workload','inconclusive','caveat','{"machine_busy":true,"sentinel_drift":0.12}');
            \\INSERT INTO notes(target_id,severity,code,message) VALUES
            \\ (1,'caveat','instrumented','instrumented'),
            \\ (1,'caveat','max_growth_cannot_be_checked','max_growth Linear cannot be checked.');
        );
        try writer.finish();
    }
    var ro = try db.Database.openReadOnly(path);
    defer ro.close();
    const md = try renderSuiteReport(a, ro, path, "TARGET", .{ .command = "suite", .format = .md });
    try std.testing.expect(std.mem.indexOf(u8, md, "[spec_or_invariant_defect] too few sizes (bench_workload)") != null);
}

test "benchmark crashes take priority over insufficient sizes and runner noise" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try testSuiteDbPath(dir, "bench-crashes.sqlite");
    defer std.testing.allocator.free(path);
    {
        var writer = try db.Database.create(path);
        defer writer.close();
        try writer.exec(
            \\UPDATE run_meta SET status='findings', executable='./suite' WHERE id=1;
            \\INSERT INTO targets(target_id,seq_order,name,kind,status,validity_json) VALUES
            \\ (1,1,'one size','bench_workload','finding',NULL),
            \\ (2,2,'noisy run','bench_workload','finding','{"machine_busy":true}'),
            \\ (3,3,'noisy setup','bench_workload','finding','{"sentinel_drift":0.12}'),
            \\ (4,4,'stopped worker','bench_workload','inconclusive','{"machine_busy":true}');
            \\INSERT INTO notes(target_id,severity,code,message) VALUES
            \\ (1,'caveat','max_growth_cannot_be_checked','max_growth Linear cannot be checked.');
            \\INSERT INTO bench_cases(target_id,case_index,label,runs,warmup_runs,wall_ns,cpu_runs,cpu_wall_ns,start_offset_ms,failed_stage,failed_reason)
            \\ SELECT target_id,0,'first',0,0,0,0,0,0,
            \\ CASE target_id WHEN 3 THEN 'setup' WHEN 4 THEN 'worker' ELSE 'run' END,
            \\ CASE target_id WHEN 4 THEN 'stopped from outside: TERM' ELSE '[roc crashed] boom' END FROM targets;
        );
        try writer.finish();
    }
    var ro = try db.Database.openReadOnly(path);
    defer ro.close();
    const md = try renderSuiteReport(a, ro, path, "TARGET", .{ .command = "suite", .format = .md });
    const queue = try ro.prepare("SELECT repair_class, target_name FROM v_repair_queue ORDER BY target_id");
    defer queue.finalize();
    for ([_][]const u8{ "code_defect", "code_defect", "spec_or_invariant_defect", "artifact_or_environment_drift" }) |expected| {
        try std.testing.expectEqual(.row, try queue.step());
        try std.testing.expectEqualStrings(expected, queue.column(0).text);
        const heading = try std.fmt.allocPrint(a, "[{s}] {s} (bench_workload): bench_case_failed", .{ expected, queue.column(1).text });
        try std.testing.expect(std.mem.indexOf(u8, md, heading) != null);
    }
}

test "the files of a run do not depend on the length of the working directory" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const scratch = (try scratchDir(arena.allocator(), "roc-star-test")).?;
    defer std.Io.Dir.cwd().deleteDir(std.testing.io, scratch) catch {};
    try std.testing.expect(std.fs.path.isAbsolute(scratch));
    try std.Io.Dir.cwd().access(std.testing.io, scratch, .{});
}
