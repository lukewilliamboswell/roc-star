// Keep the test root in src so the report server can import the shared host and database modules.
test {
    _ = @import("perf/bench_cases.zig");
    _ = @import("perf/bench_command.zig");
    _ = @import("perf/bench_serve.zig");
    _ = @import("perf/bench_stats.zig");
    _ = @import("perf/budget.zig");
    _ = @import("perf/counters.zig");
    _ = @import("perf/capture.zig");
    _ = @import("perf/frames_x64.zig");
    _ = @import("perf/growth_limit.zig");
    _ = @import("perf/model.zig");
    _ = @import("perf/origins.zig");
    _ = @import("perf/report.zig");
    _ = @import("perf/sampler.zig");
    _ = @import("perf/search.zig");
    _ = @import("perf/source_files.zig");
    _ = @import("perf/suite_serve.zig");
    _ = @import("commands.zig");
    _ = @import("recorded_commands.zig");
    _ = @import("perf/symbols.zig");
    _ = @import("perf/unwind.zig");
    _ = @import("query_order.zig");
    _ = @import("report_db.zig");
    _ = @import("suite_ingest.zig");
    _ = @import("suite_command.zig");
    _ = @import("suite_advice.zig");
    _ = @import("suite_reasons.zig");
    _ = @import("suite_trace.zig");
    _ = @import("trace_validate.zig");
    _ = @import("verdict.zig");
    _ = @import("exit_cause.zig");
    _ = @import("minimize.zig");
    _ = @import("crash_probe.zig");
    if (!@import("native.zig").windows) _ = @import("c_malloc.zig");
    _ = @import("coverage.zig");
    _ = @import("windows_job.zig");
}
