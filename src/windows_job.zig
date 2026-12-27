//! Windows has no fork. Re-execute this target with a private stdin request
//! for a benchmark case or re-profile. Drain both pipes while supervising
//! the job so large reports cannot block the worker at process exit.
const std = @import("std");
const native = @import("native.zig");
const job_child = @import("job_child.zig");
const Allocator = std.mem.Allocator;
const io = @import("perf/profile_command.zig").io;
const Job = @This();

// How the owner wants its children run: these outlive a run.
out_cap: usize = 1 << 20,
memory_limit: u64 = 0,

// One run, from `start` to `deinit`. Set `deadline_ns` after starting it.
child: ?std.process.Child = null,
group: ?*anyopaque = null,
pid: u32 = 0,
out: std.ArrayList(u8) = .empty,
progress: std.ArrayList(u8) = .empty,
messages: std.ArrayList(u8) = .empty,
started_ns: u64 = 0,
deadline_ns: u64 = std.math.maxInt(u64),
status: ?u32 = null,
cancelled: bool = false,
timed_out: bool = false,
over_limit: bool = false,
bench_progress: bool = false,

// Only Windows has these: see `win32` in native.zig.
const win32 = if (native.windows) struct {
    extern fn star_rss(*anyopaque) u64;
    extern "c" fn _setmode(c_int, c_int) c_int;
} else struct {};

pub fn running(self: *const Job) bool {
    return self.child != null;
}

pub fn finished(self: *const Job) bool {
    return self.status != null;
}

pub fn succeeded(self: *const Job) bool {
    return self.status == 0;
}

pub fn outcome(self: *const Job, buf: []u8) []const u8 {
    if (self.cancelled) return "was cancelled";
    if (self.timed_out) return "was stopped at its deadline";
    if (self.over_limit) return "exceeded the memory limit";
    const code = self.status orelse return "is running";
    return std.fmt.bufPrint(buf, "exited with status {d}", .{code}) catch "exited";
}

pub fn exec(self: *Job, arena: Allocator, argv: []const []const u8, env: []const []const u8) !void {
    try self.start(arena, argv, env, null);
}

pub fn request(self: *Job, arena: Allocator, argv: []const []const u8, value: anytype) !void {
    const data = try std.json.Stringify.valueAlloc(arena, value, .{ .emit_strings_as_arrays = true });
    try self.start(arena, argv, &.{}, data);
}

pub fn receive(comptime T: type, arena: Allocator) !T {
    // The parent reads a binary result or an unmodified JSON document.
    if (win32._setmode(1, 0x8000) < 0) return error.CannotSetBinaryMode;
    var buffer: [8192]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io(), &buffer);
    const bytes = try reader.interface.allocRemaining(arena, .limited(512 << 20));
    return std.json.parseFromSliceLeaky(T, arena, bytes, .{});
}

fn start(self: *Job, arena: Allocator, argv: []const []const u8, env: []const []const u8, data: ?[]const u8) !void {
    if (self.child != null) return error.JobStillRunning;
    self.reset();
    var map = std.process.Environ.Map.init(arena);
    defer map.deinit();
    if (env.len > 0) {
        const entries = native.__p__environ().*;
        var i: usize = 0;
        while (entries[i]) |entry| : (i += 1) {
            const kv = std.mem.span(entry);
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            if (eq > 0) try map.put(kv[0..eq], kv[eq + 1 ..]);
        }
        for (env) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return error.BadEnvironment;
            if (std.mem.eql(u8, kv[0..eq], "ROC_STAR_BENCH_PROGRESS")) self.bench_progress = true;
            try map.put(kv[0..eq], kv[eq + 1 ..]);
        }
    }
    const held = try job_child.spawn(io(), .{
        .argv = argv,
        .stdin = if (data != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .environ_map = if (env.len == 0) null else &map,
    }, &job_child.whole);
    var child = held.child;
    errdefer child.kill(io());
    const group = held.job.?;
    errdefer _ = native.CloseHandle(group);
    if (data) |bytes| {
        try child.stdin.?.writeStreamingAll(io(), bytes);
        child.stdin.?.close(io());
        child.stdin = null;
    }
    self.child = child;
    self.pid = native.GetProcessId(child.id.?);
    self.group = group;
    self.started_ns = native.nowNs();
}

// Windows pipes cannot be passed to WSAPoll. The server ticks jobs itself.
pub fn addFds(_: *const Job, _: *std.ArrayList(c_int), _: Allocator) void {}

fn drain(gpa: Allocator, pipe: std.Io.File, buf: *std.ArrayList(u8), cap: usize) !void {
    var chunk: [65536]u8 = undefined;
    for (0..32) |_| {
        const n = native.star_read_pipe(pipe.handle, &chunk, chunk.len);
        if (n == -2 or n == 0) return;
        if (n < 0) return error.ReadFailed;
        try buf.appendSlice(gpa, chunk[0..@intCast(n)]);
        if (buf.items.len > cap) {
            const drop = buf.items.len - cap / 2;
            std.mem.copyForwards(u8, buf.items[0 .. buf.items.len - drop], buf.items[drop..]);
            buf.items.len -= drop;
        }
    }
}

fn read(self: *Job, gpa: Allocator) !void {
    const child = self.child.?;
    try drain(gpa, child.stdout.?, if (self.bench_progress) &self.progress else &self.out, self.out_cap);
    try drain(gpa, child.stderr.?, if (self.bench_progress) &self.out else &self.messages, 1 << 20);
}

pub fn poll(self: *Job, gpa: Allocator) void {
    const child = if (self.child) |*c| c else return;
    self.read(gpa) catch return self.kill(gpa);
    const handle = child.id.?;
    const waited = native.WaitForSingleObject(handle, 0);
    self.over_limit = self.memory_limit != 0 and win32.star_rss(handle) > self.memory_limit;
    // A process that has ended is not late for being noticed late.
    self.timed_out = waited != 0 and native.nowNs() >= self.deadline_ns;
    if (self.timed_out or self.over_limit or self.cancelled) return self.kill(gpa);
    switch (waited) {
        0 => {
            self.read(gpa) catch return self.kill(gpa);
            var raw_code: u32 = 1;
            const got_code = native.GetExitCodeProcess(handle, &raw_code) != 0;
            _ = child.wait(io()) catch {};
            self.status = if (got_code) raw_code else 1;
            self.finish();
        },
        258 => {},
        else => self.kill(gpa),
    }
}

fn finish(self: *Job) void {
    _ = native.CloseHandle(self.group.?);
    self.group = null;
    self.child = null;
}

pub fn cancel(self: *Job) void {
    if (self.running()) self.cancelled = true;
}

pub fn kill(self: *Job, _: Allocator) void {
    if (self.child) |*child| {
        child.kill(io());
        self.status = 1;
        self.finish();
    }
}

/// Forget the last run, keeping its buffers to fill again and the owner's
/// settings. A field added to `Job` is reset unless it is named here.
fn reset(self: *Job) void {
    self.out.clearRetainingCapacity();
    self.progress.clearRetainingCapacity();
    self.messages.clearRetainingCapacity();
    self.* = .{
        .out_cap = self.out_cap,
        .memory_limit = self.memory_limit,
        .out = self.out,
        .progress = self.progress,
        .messages = self.messages,
    };
}

/// Stop the run and free what it held. The job can start another.
pub fn deinit(self: *Job, gpa: Allocator) void {
    self.kill(gpa);
    self.out.deinit(gpa);
    self.progress.deinit(gpa);
    self.messages.deinit(gpa);
    self.out = .empty;
    self.progress = .empty;
    self.messages = .empty;
    self.reset();
}

test "one job runs again after any ending, with nothing left of the run before" {
    if (!native.windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wait = struct {
        fn wait(job: *Job) !void {
            for (0..1000) |_| {
                job.poll(std.testing.allocator);
                if (job.finished()) return;
                native.Sleep(5);
            }
            return error.TestJobDidNotFinish;
        }
    }.wait;
    const hang: []const []const u8 = &.{ "cmd.exe", "/c", "ping -n 30 127.0.0.1 >nul" };
    // `deinit` between runs, as the servers do, and without it.
    for ([_]bool{ true, false }) |release| {
        var job: Job = .{ .out_cap = 4096 };
        defer job.deinit(gpa);
        try job.exec(arena, &.{ "cmd.exe", "/c", "echo first& echo first problem 1>&2& exit 3" }, &.{"ROC_STAR_BENCH_PROGRESS=3"});
        try std.testing.expectError(error.JobStillRunning, job.exec(arena, hang, &.{}));
        try wait(&job);
        try std.testing.expectEqual(@as(?u32, 3), job.status);
        if (release) job.deinit(gpa);

        // A finished job must not make the next one look finished.
        try job.exec(arena, &.{ "cmd.exe", "/c", "echo second" }, &.{});
        try std.testing.expect(job.running() and !job.finished());
        try wait(&job);
        try std.testing.expect(job.succeeded());
        try std.testing.expectEqualStrings("second", std.mem.trim(u8, job.out.items, " \r\n"));
        try std.testing.expectEqual(@as(usize, 0), job.messages.items.len + job.progress.items.len);
        try std.testing.expectEqual(@as(usize, 4096), job.out_cap);

        try job.exec(arena, hang, &.{});
        job.cancel();
        try wait(&job);
        try std.testing.expect(job.cancelled and !job.succeeded());
        if (release) job.deinit(gpa);

        // Neither a cancellation nor a deadline carries over.
        try job.exec(arena, hang, &.{});
        job.deadline_ns = job.started_ns;
        try wait(&job);
        try std.testing.expect(job.timed_out and !job.cancelled);
        if (release) job.deinit(gpa);
        try job.exec(arena, &.{ "cmd.exe", "/c", "echo last" }, &.{});
        try wait(&job);
        try std.testing.expect(job.succeeded() and !job.timed_out and !job.cancelled);
    }
}
