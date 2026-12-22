//! The local report server behind `TARGET profile --serve` and
//! `TARGET bench --serve`: it serves the embedded report app and answers the
//! app's API (profile_serve.zig, bench_serve.zig) from the target itself.
//!
//! A minimal single-threaded HTTP/1.1 server. One `poll` loop multiplexes the
//! listener, up to `max_connections` clients and the pipes of the child
//! processes that do the measuring (`Job`), so the server keeps answering
//! while a measurement runs, and a workload that crashes or hangs takes only
//! its child down. A request can be answered later (`Response.later`): the
//! connection waits until the app has the answer, without blocking others.
//!
//! Security model, for a server any local process or web page could reach:
//! * it binds 127.0.0.1 only;
//! * only `Host: 127.0.0.1:PORT` / `localhost:PORT` is answered (DNS
//!   rebinding), and a request whose `Origin` or `Sec-Fetch-Site` says it
//!   comes from another site is refused for anything but GET/HEAD;
//! * every `/api/` request must carry this run's access token, 128 random
//!   bits, in the `X-Roc-Star-Token` header. The token is only in the URL the
//!   target prints and opens (`/#token=...`; a fragment never reaches a
//!   server log or a `Referer`), so another local process or page cannot
//!   read the data or start work; a custom header also makes any
//!   cross-origin request a CORS preflight, which this server never grants;
//! * requests are bounded (`max_head`, `max_body`) and time out, and only
//!   the embedded assets and `/api/*` exist, so no path reaches the files;
//! * child processes run in their own process group and are killed when
//!   cancelled, when they pass their deadline, and when the server stops
//!   (Ctrl-C or SIGTERM), so stopping leaves nothing running.

const std = @import("std");
const native = @import("../native.zig");
const builtin = @import("builtin");
const assets = @import("assets.zig");

pub const preferred_port: u16 = 8270;
const port_attempts = 20;
const max_connections = 32;
const max_head = 16 * 1024;
const max_body = 256 * 1024;
/// A request must arrive completely within this long of its first byte.
const request_timeout_ns = 10 * std.time.ns_per_s;
/// An idle keep-alive connection is closed after this long.
const idle_timeout_ns = 60 * std.time.ns_per_s;
/// How long a client may take nothing of its answer.
const send_timeout_ns = 5 * std.time.ns_per_s;
pub const token_header = "x-roc-star-token";

fn writeFd(fd: c_int, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const n = native.write(fd, left.ptr, left.len);
        if (n <= 0) return;
        left = left[@intCast(n)..];
    }
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buffer: [4096]u8 = undefined;
    writeFd(1, std.fmt.bufPrint(&buffer, fmt, args) catch return);
}

pub const nowNs = native.nowNs;

// ---------------------------------------------------------------------------
// The app the server answers for

pub const Request = struct {
    method: []const u8,
    target: []const u8,
    path: []const u8,
    query: []const u8,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    sec_fetch_site: ?[]const u8 = null,
    token: ?[]const u8 = null,
    content_length: usize = 0,
    keep_alive: bool,
    body: []const u8 = "",

    pub fn isGet(r: Request) bool {
        return std.mem.eql(u8, r.method, "GET") or std.mem.eql(u8, r.method, "HEAD");
    }
    pub fn isPost(r: Request) bool {
        return std.mem.eql(u8, r.method, "POST");
    }
};

pub const Response = struct {
    status: u16 = 200,
    content_type: []const u8 = "application/json",
    body: []const u8 = "",
    gzip: bool = false,
    api: bool = true,
    close: bool = false,
    extra_headers: []const u8 = "",
    /// Answer later: the app's `later` returns the answer for this ticket
    /// once it has one. The connection waits; others are answered meanwhile.
    later: ?u32 = null,
};

pub const App = struct {
    ctx: *anyopaque,
    /// Answer one `/api/` request (the path without `/api/`).
    handle: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, api: []const u8, r: Request) Response,
    /// The answer for a ticket of `Response.later`, or null while pending.
    later: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, ticket: u32) ?Response,
    /// Called once per loop turn: advance the app's jobs.
    tick: *const fn (ctx: *anyopaque) void,
    /// The pipe descriptors the app's jobs wait on.
    fds: *const fn (ctx: *anyopaque, out: *std.ArrayList(c_int), gpa: std.mem.Allocator) void,
    /// Kill everything the app started (the server is stopping).
    shutdown: *const fn (ctx: *anyopaque) void,
    /// What is served, for the console: "the profile of T".
    what: []const u8,
    initial_route: []const u8 = "",
};

pub fn runSuite(path: []const u8, options: Options) noreturn {
    @import("suite_serve.zig").run(path, null, options);
}

pub fn runLiveSuite(path: []const u8, executable: []const u8, options: Options) noreturn {
    @import("suite_serve.zig").run(path, executable, options);
}

pub const Options = struct { port: ?u16 = null, open_browser: bool = true };

// ---------------------------------------------------------------------------
// Helpers for apps

pub fn writeJson(arena: std.mem.Allocator, value: anytype) []const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    j.write(value) catch return "{}";
    return out.written();
}

pub fn errorJson(arena: std.mem.Allocator, status: u16, message: []const u8) Response {
    return .{ .status = status, .body = writeJson(arena, .{ .@"error" = message }) };
}

pub fn methodNotAllowed(arena: std.mem.Allocator, allow: []const u8) Response {
    var r = errorJson(arena, 405, "method not allowed");
    r.extra_headers = std.fmt.allocPrint(arena, "Allow: {s}\r\n", .{allow}) catch "";
    return r;
}

pub fn queryParam(arena: std.mem.Allocator, query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], key)) continue;
        return percentDecode(arena, pair[eq + 1 ..]) catch null;
    }
    return null;
}

fn percentDecode(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '+') {
            try out.append(arena, ' ');
        } else if (c == '%' and i + 2 < s.len) {
            const v = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return error.BadEscape;
            try out.append(arena, v);
            i += 2;
        } else if (c == '%') {
            return error.BadEscape;
        } else try out.append(arena, c);
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// Child processes

extern "c" var environ: [*:null]const ?[*:0]const u8;

/// The process groups of running jobs, for the signal handler.
const max_groups = 16;
var groups: [max_groups]std.atomic.Value(std.c.pid_t) = @splat(.init(0));

fn track(pid: std.c.pid_t) void {
    for (&groups) |*g| if (g.cmpxchgStrong(0, pid, .acq_rel, .acquire) == null) return;
}

fn untrack(pid: std.c.pid_t) void {
    for (&groups) |*g| _ = g.cmpxchgStrong(pid, 0, .acq_rel, .acquire);
}

fn killGroups() void {
    if (native.windows) return;
    for (&groups) |*g| {
        const pid = g.load(.acquire);
        if (pid > 0) _ = std.c.kill(-pid, .KILL);
    }
}

/// A child process in its own process group, with up to two pipes read
/// without blocking: `out` (its stdout and stderr, or a forked function's
/// result) and `progress` (descriptor 3 of an executed child).
pub const Job = if (native.windows) @import("../windows_job.zig") else struct {
    pid: std.c.pid_t = 0,
    out_fd: c_int = -1,
    progress_fd: c_int = -1,
    out: std.ArrayList(u8) = .empty,
    progress: std.ArrayList(u8) = .empty,
    /// The most of `out` kept (its end is kept when it is longer).
    out_cap: usize = 1 << 20,
    started_ns: u64 = 0,
    deadline_ns: u64 = std.math.maxInt(u64),
    /// The raw wait status, once reaped.
    status: ?u32 = null,
    cancelled: bool = false,
    timed_out: bool = false,

    pub fn running(self: *const Job) bool {
        return self.pid != 0 and self.status == null;
    }

    pub fn finished(self: *const Job) bool {
        return self.status != null;
    }

    /// Exited normally with status 0.
    pub fn succeeded(self: *const Job) bool {
        const s = self.status orelse return false;
        return std.c.W.IFEXITED(s) and std.c.W.EXITSTATUS(s) == 0;
    }

    /// How the child ended, after "the target": "exited with status 2",
    /// "was killed by signal 11".
    pub fn outcome(self: *const Job, buf: []u8) []const u8 {
        if (self.cancelled) return "was cancelled";
        if (self.timed_out) return "was stopped at its deadline";
        const s = self.status orelse return "is running";
        if (std.c.W.IFEXITED(s)) return std.fmt.bufPrint(buf, "exited with status {d}", .{std.c.W.EXITSTATUS(s)}) catch "exited";
        if (std.c.W.IFSIGNALED(s)) return std.fmt.bufPrint(buf, "was killed by signal {d}", .{@backingInt(std.c.W.TERMSIG(s))}) catch "was killed";
        return "ended";
    }

    fn pipe() ![2]c_int {
        var fds: [2]c_int = undefined;
        if (std.c.pipe(&fds) != 0) return error.CannotCreatePipe;
        return fds;
    }

    fn nonblocking(fd: c_int) void {
        const flags: u32 = @bitCast(std.c.O{ .NONBLOCK = true });
        _ = std.c.fcntl(fd, std.c.F.SETFL, flags);
        _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    }

    /// Run `func(ctx, fd)` in a forked child that writes its result to `fd`
    /// and exits. The child has this process's state at the fork.
    pub fn fork(self: *Job, func: *const fn (ctx: *anyopaque, fd: c_int) noreturn, ctx: *anyopaque) !void {
        const p = try pipe();
        const pid = std.c.fork();
        if (pid < 0) {
            _ = std.c.close(p[0]);
            _ = std.c.close(p[1]);
            return error.CannotFork;
        }
        if (pid == 0) {
            _ = std.c.setpgid(0, 0);
            _ = std.c.close(p[0]);
            restoreChildSignals();
            func(ctx, p[1]);
        }
        _ = std.c.setpgid(pid, pid);
        _ = std.c.close(p[1]);
        nonblocking(p[0]);
        self.* = .{ .pid = pid, .out_fd = p[0], .started_ns = nowNs() };
        track(pid);
    }

    /// Execute `argv` (argv[0] a path) in a child whose stdout and stderr
    /// go to `out` and descriptor 3 to `progress`. `env` is added to this
    /// process's environment.
    pub fn exec(self: *Job, arena: std.mem.Allocator, argv: []const []const u8, env: []const []const u8) !void {
        const args = try arena.alloc(?[*:0]const u8, argv.len + 1);
        for (argv, 0..) |a, i| args[i] = (try arena.dupeSentinel(u8, a, 0)).ptr;
        args[argv.len] = null;
        var envs: std.ArrayList(?[*:0]const u8) = .empty;
        for (env) |e| try envs.append(arena, (try arena.dupeSentinel(u8, e, 0)).ptr);
        var i: usize = 0;
        while (environ[i]) |e| : (i += 1) try envs.append(arena, e);
        try envs.append(arena, null);
        const out = try pipe();
        const prog = pipe() catch |err| {
            _ = std.c.close(out[0]);
            _ = std.c.close(out[1]);
            return err;
        };
        const pid = std.c.fork();
        if (pid < 0) {
            for ([_]c_int{ out[0], out[1], prog[0], prog[1] }) |fd| _ = std.c.close(fd);
            return error.CannotFork;
        }
        if (pid == 0) {
            _ = std.c.setpgid(0, 0);
            restoreChildSignals();
            const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
            if (devnull >= 0) _ = std.c.dup2(devnull, 0);
            _ = std.c.dup2(out[1], 1);
            _ = std.c.dup2(out[1], 2);
            _ = std.c.dup2(prog[1], 3);
            const envp: [*:null]const ?[*:0]const u8 = @ptrCast(envs.items.ptr);
            const argvp: [*:null]const ?[*:0]const u8 = @ptrCast(args.ptr);
            _ = std.c.execve(args[0].?, argvp, envp);
            writeFd(2, "roc-star: cannot execute the target\n");
            std.c._exit(127);
        }
        _ = std.c.setpgid(pid, pid);
        _ = std.c.close(out[1]);
        _ = std.c.close(prog[1]);
        nonblocking(out[0]);
        nonblocking(prog[0]);
        self.* = .{ .pid = pid, .out_fd = out[0], .progress_fd = prog[0], .started_ns = nowNs() };
        track(pid);
    }

    pub fn addFds(self: *const Job, out: *std.ArrayList(c_int), gpa: std.mem.Allocator) void {
        if (self.out_fd >= 0) out.append(gpa, self.out_fd) catch {};
        if (self.progress_fd >= 0) out.append(gpa, self.progress_fd) catch {};
    }

    fn drain(gpa: std.mem.Allocator, fd: *c_int, buf: *std.ArrayList(u8), cap: usize) void {
        if (fd.* < 0) return;
        var chunk: [16384]u8 = undefined;
        while (true) {
            const n = std.c.read(fd.*, &chunk, chunk.len);
            if (n > 0) {
                buf.appendSlice(gpa, chunk[0..@intCast(n)]) catch {};
                if (buf.items.len > cap) {
                    const drop = buf.items.len - cap / 2;
                    std.mem.copyForwards(u8, buf.items[0 .. buf.items.len - drop], buf.items[drop..]);
                    buf.items.len -= drop;
                }
                continue;
            }
            if (n < 0) {
                const e = std.c.errno(n);
                if (e == .INTR) continue;
                if (e == .AGAIN) return;
            }
            _ = std.c.close(fd.*);
            fd.* = -1;
            return;
        }
    }

    /// Read what the pipes hold, enforce the deadline, and reap the child
    /// once it has exited and its pipes are closed.
    pub fn poll(self: *Job, gpa: std.mem.Allocator) void {
        if (self.pid == 0 or self.status != null) return;
        drain(gpa, &self.out_fd, &self.out, self.out_cap);
        drain(gpa, &self.progress_fd, &self.progress, 1 << 16);
        var status: c_int = 0;
        const r = std.c.waitpid(self.pid, &status, std.c.W.NOHANG);
        // A process that has ended is not late for being noticed late.
        if (r == 0 and nowNs() > self.deadline_ns and !self.timed_out) {
            self.timed_out = true;
            _ = std.c.kill(-self.pid, .KILL);
        }
        if (r == self.pid) {
            // Its group (a bench child's own per-case children) goes too.
            _ = std.c.kill(-self.pid, .KILL);
            drain(gpa, &self.out_fd, &self.out, self.out_cap);
            drain(gpa, &self.progress_fd, &self.progress, 1 << 16);
            if (self.out_fd >= 0) _ = std.c.close(self.out_fd);
            if (self.progress_fd >= 0) _ = std.c.close(self.progress_fd);
            self.out_fd = -1;
            self.progress_fd = -1;
            self.status = @bitCast(status);
            untrack(self.pid);
        } else if (r < 0 and std.c.errno(r) == .CHILD) {
            self.status = 0xff00;
            untrack(self.pid);
        }
    }

    pub fn cancel(self: *Job) void {
        if (!self.running()) return;
        self.cancelled = true;
        _ = std.c.kill(-self.pid, .KILL);
    }

    /// Kill and reap (the server is stopping).
    pub fn kill(self: *Job, gpa: std.mem.Allocator) void {
        if (!self.running()) return;
        _ = std.c.kill(-self.pid, .KILL);
        var status: c_int = 0;
        _ = std.c.waitpid(self.pid, &status, 0);
        self.status = @bitCast(status);
        self.cancelled = true;
        if (self.out_fd >= 0) _ = std.c.close(self.out_fd);
        if (self.progress_fd >= 0) _ = std.c.close(self.progress_fd);
        self.out_fd = -1;
        self.progress_fd = -1;
        untrack(self.pid);
        _ = gpa;
    }

    pub fn deinit(self: *Job, gpa: std.mem.Allocator) void {
        self.kill(gpa);
        self.out.deinit(gpa);
        self.progress.deinit(gpa);
    }
};

/// A child must not run the server's Ctrl-C handler.
fn restoreChildSignals() void {
    var dfl: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.DFL }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&dfl.mask);
    _ = std.c.sigaction(.INT, &dfl, null);
    _ = std.c.sigaction(.TERM, &dfl, null);
    _ = std.c.sigaction(.PIPE, &dfl, null);
    onHangup(&dfl);
}

// ---------------------------------------------------------------------------
// Sockets (libc; the host keeps away from std.Io networking)

const AF_INET = std.c.AF.INET;
const SOCK_STREAM = std.c.SOCK.STREAM;
const SOL_SOCKET = std.c.SOL.SOCKET;

var stop_requested: bool = false;

/// The first Ctrl-C stops the loop at its next turn; a second one kills
/// every job's process group and exits at once.
fn onSignal(_: std.c.SIG) callconv(.c) void {
    requestStop();
}

pub fn requestStop() callconv(.c) void {
    if (@atomicRmw(bool, &stop_requested, .Xchg, true, .acq_rel)) {
        killGroups();
        std.c._exit(130);
    }
}

/// Do `action` when the terminal closes, unless `nohup` asked to ignore that.
pub fn onHangup(action: *const std.c.Sigaction) void {
    var old: std.c.Sigaction = undefined;
    if (std.c.sigaction(.HUP, null, &old) != 0 or old.handler.handler == std.c.SIG.IGN) return;
    _ = std.c.sigaction(.HUP, action, null);
}

fn installSignals() void {
    if (native.windows) return native.star_interrupt(&requestStop);
    var action: std.c.Sigaction = .{ .handler = .{ .handler = &onSignal }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&action.mask);
    // No SA_RESTART: poll returns EINTR and the loop sees the flag.
    _ = std.c.sigaction(.INT, &action, null);
    _ = std.c.sigaction(.TERM, &action, null);
    onHangup(&action);
    var ignore: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.IGN }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&ignore.mask);
    // A browser closing a connection mid-answer must not kill the target.
    _ = std.c.sigaction(.PIPE, &ignore, null);
}

const Socket = if (native.windows) isize else c_int;
const PollFd = if (native.windows) extern struct { fd: Socket, events: i16, revents: i16 } else std.c.pollfd;
const readable = if (native.windows) 0x0100 else std.c.POLL.IN;
const writable = if (native.windows) 0x0010 else std.c.POLL.OUT;
// Only Windows has these: see `win32` in ../native.zig.
const win32 = if (native.windows) struct {
    extern fn star_listen(port: u16) Socket;
    extern fn star_accept(listener: Socket) Socket;
    extern fn star_browser(url: [*:0]const u8) c_int;
    extern "ws2_32" fn WSAPoll(fds: [*]PollFd, count: u32, timeout: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn closesocket(fd: Socket) callconv(.winapi) c_int;
    extern "ws2_32" fn send(fd: Socket, data: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn recv(fd: Socket, data: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn ioctlsocket(fd: Socket, command: c_long, value: *c_ulong) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
} else struct {};
const winsock = struct {
    extern "ws2_32" fn getsockname(fd: Socket, name: *std.c.sockaddr.in, len: *c_int) callconv(.winapi) c_int;
};
const closeSocket = if (native.windows) win32.closesocket else std.c.close;

fn listenOn(port: u16) ?Socket {
    if (native.windows) {
        const fd = win32.star_listen(port);
        return if (fd == -1) null else fd;
    }
    const fd = std.c.socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return null;
    _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    const one: c_int = 1;
    _ = std.c.setsockopt(fd, SOL_SOCKET, std.c.SO.REUSEADDR, &one, @sizeOf(c_int));
    var addr: std.c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f00_0001) };
    if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)) != 0 or std.c.listen(fd, 64) != 0) {
        _ = std.c.close(fd);
        return null;
    }
    return fd;
}

/// The port that `listener` is bound to, which the system chose if it was
/// asked for port 0.
fn boundPort(listener: Socket) ?u16 {
    var addr: std.c.sockaddr.in = undefined;
    if (native.windows) {
        var len: c_int = @sizeOf(std.c.sockaddr.in);
        if (winsock.getsockname(listener, &addr, &len) != 0) return null;
    } else {
        var len: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
        if (std.c.getsockname(listener, @ptrCast(&addr), &len) != 0) return null;
    }
    return std.mem.bigToNative(u16, addr.port);
}

/// One loop serves every connection, so none of them may make it wait.
fn prepareConnection(fd: Socket) bool {
    if (native.windows) {
        var on: c_ulong = 1;
        const nonblocking: c_long = @bitCast(@as(c_ulong, 0x8004667E)); // FIONBIO
        return win32.ioctlsocket(fd, nonblocking, &on) == 0;
    }
    _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    if (builtin.os.tag.isDarwin()) {
        const one: c_int = 1;
        _ = std.c.setsockopt(fd, SOL_SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    return true;
}

const Transfer = union(enum) { bytes: usize, blocked, closed };

fn transferred(n: anytype) Transfer {
    if (n > 0) return .{ .bytes = @intCast(n) };
    if (n == 0) return .closed;
    if (native.windows) return if (win32.WSAGetLastError() == 10035) .blocked else .closed; // WSAEWOULDBLOCK
    return switch (std.c.errno(n)) {
        .AGAIN, .INTR => .blocked,
        else => .closed,
    };
}

fn sendSome(fd: Socket, bytes: []const u8) Transfer {
    return transferred(if (native.windows) win32.send(fd, bytes.ptr, @intCast(@min(bytes.len, 1 << 20)), 0) else std.c.send(fd, bytes.ptr, bytes.len, std.c.MSG.DONTWAIT));
}

fn receiveSome(fd: Socket, into: []u8) Transfer {
    return transferred(if (native.windows) win32.recv(fd, into.ptr, @intCast(into.len), 0) else std.c.recv(fd, into.ptr, into.len, std.c.MSG.DONTWAIT));
}

/// Open `url` in the default browser: `open` on macOS, `xdg-open` elsewhere.
fn openBrowser(url: [:0]const u8) void {
    if (native.windows) {
        if (win32.star_browser(url) == 0) print("  open the URL in a browser\n", .{});
        return;
    }
    const opener: [:0]const u8 = if (builtin.os.tag.isDarwin()) "/usr/bin/open" else "xdg-open";
    const pid = std.c.fork();
    if (pid < 0) {
        print("  could not start {s}; open the URL yourself\n", .{opener});
        return;
    }
    if (pid == 0) {
        restoreChildSignals();
        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDWR });
        if (devnull >= 0) {
            _ = std.c.dup2(devnull, 0);
            _ = std.c.dup2(devnull, 1);
            _ = std.c.dup2(devnull, 2);
        }
        const argv = [_:null]?[*:0]const u8{ opener.ptr, url.ptr };
        if (builtin.os.tag.isDarwin()) {
            _ = std.c.execve(opener.ptr, &argv, environ);
        } else {
            _ = execvp(opener.ptr, &argv);
        }
        std.c._exit(127);
    }
    var status: c_int = 0;
    // `open` and `xdg-open` hand the URL over and return.
    _ = std.c.waitpid(pid, &status, 0);
    const s: u32 = @bitCast(status);
    if (!(std.c.W.IFEXITED(s) and std.c.W.EXITSTATUS(s) == 0)) print("  {s} did not open a browser; open the URL yourself\n", .{opener});
}

extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

fn randomToken(buf: *[32]u8) void {
    var bytes: [16]u8 = undefined;
    if (native.windows) {
        std.Io.Threaded.global_single_threaded.io().randomSecure(&bytes) catch std.c._exit(2);
        buf.* = std.fmt.bytesToHex(bytes, .lower);
        return;
    }
    var got: usize = 0;
    const fd = std.c.open("/dev/urandom", .{ .ACCMODE = .RDONLY });
    if (fd >= 0) {
        while (got < bytes.len) {
            const n = std.c.read(fd, bytes[got..].ptr, bytes.len - got);
            if (n <= 0) break;
            got += @intCast(n);
        }
        _ = std.c.close(fd);
    }
    if (got < bytes.len) {
        print("roc-star: cannot read /dev/urandom for the server's access token\n", .{});
        std.c._exit(2);
    }
    const digits = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        buf[2 * i] = digits[b >> 4];
        buf[2 * i + 1] = digits[b & 15];
    }
}

/// Equal without an early exit, so the time taken says nothing about how
/// much of a guess matched.
fn tokenMatches(given: ?[]const u8, token: []const u8) bool {
    const g = given orelse return false;
    if (g.len != token.len) return false;
    var diff: u8 = 0;
    for (g, token) |a, b| diff |= a ^ b;
    return diff == 0;
}

// ---------------------------------------------------------------------------
// HTTP

const Conn = struct {
    fd: Socket,
    buf: std.ArrayList(u8) = .empty,
    /// When the current request's first byte arrived (0: none pending).
    started_ns: u64 = 0,
    last_ns: u64,
    /// Waiting for a `later` answer: the ticket and how to send it.
    waiting: ?struct { ticket: u32, head_only: bool, keep_alive: bool, consumed: usize } = null,
    /// The answer that the client has not taken yet, from `sent` on. The next
    /// request is read once it is empty.
    out: std.ArrayList(u8) = .empty,
    sent: usize = 0,
    /// Close the connection after `out`.
    closing: bool = false,

    fn sending(self: *const Conn) bool {
        return self.out.items.len > 0;
    }

    /// Send what the client takes now, without waiting for it. False when the
    /// connection is of no more use.
    fn flush(self: *Conn, gpa: std.mem.Allocator, now: u64) bool {
        while (self.sent < self.out.items.len) {
            switch (sendSome(self.fd, self.out.items[self.sent..])) {
                .bytes => |n| {
                    self.sent += n;
                    self.last_ns = now;
                },
                .blocked => return now -| self.last_ns <= send_timeout_ns,
                .closed => return false,
            }
        }
        self.out.clearAndFree(gpa);
        self.sent = 0;
        if (self.started_ns != 0) self.started_ns = now;
        return !self.closing;
    }

    fn deinit(self: *Conn, gpa: std.mem.Allocator) void {
        _ = closeSocket(self.fd);
        self.buf.deinit(gpa);
        self.out.deinit(gpa);
    }
};

fn reason(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        409 => "Conflict",
        410 => "Gone",
        411 => "Length Required",
        413 => "Content Too Large",
        422 => "Unprocessable Content",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        505 => "HTTP Version Not Supported",
        else => "Unknown",
    };
}

/// Answer on `conn`: queue the response and send what the client takes now.
/// False when the connection is of no more use.
fn respond(gpa: std.mem.Allocator, conn: *Conn, head_only: bool, keep_alive: bool, r: Response) bool {
    var head_buf: [1024]u8 = undefined;
    const close = r.close or !keep_alive;
    const head = std.fmt.bufPrint(&head_buf, "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n{s}{s}X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\nCross-Origin-Resource-Policy: same-origin\r\n{s}Connection: {s}\r\n\r\n", .{
        r.status,
        reason(r.status),
        r.content_type,
        r.body.len,
        if (r.gzip) "Content-Encoding: gzip\r\n" else "",
        if (r.api) "Cache-Control: no-store\r\n" else "Cache-Control: no-cache\r\n",
        r.extra_headers,
        if (close) "close" else "keep-alive",
    }) catch return false;
    const body = if (head_only) "" else r.body;
    conn.out.ensureUnusedCapacity(gpa, head.len + body.len) catch return false;
    conn.out.appendSliceAssumeCapacity(head);
    conn.out.appendSliceAssumeCapacity(body);
    conn.closing = close;
    const now = nowNs();
    conn.last_ns = now;
    return conn.flush(gpa, now);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    return false;
}

fn headerValue(line: []const u8, name: []const u8) ?[]const u8 {
    if (line.len <= name.len or line[name.len] != ':') return null;
    if (!std.ascii.eqlIgnoreCase(line[0..name.len], name)) return null;
    return std.mem.trim(u8, line[name.len + 1 ..], " \t");
}

const ParseResult = union(enum) {
    incomplete,
    bad: struct { status: u16, message: []const u8 },
    ok: struct { request: Request, consumed: usize },
};

fn parseRequest(buf: []const u8) ParseResult {
    const end = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse {
        if (buf.len > max_head) return .{ .bad = .{ .status = 431, .message = "request head too large" } };
        return .incomplete;
    };
    if (end > max_head) return .{ .bad = .{ .status = 431, .message = "request head too large" } };
    var lines = std.mem.splitSequence(u8, buf[0..end], "\r\n");
    const request_line = lines.next() orelse return .{ .bad = .{ .status = 400, .message = "no request line" } };
    var parts = std.mem.splitScalar(u8, request_line, ' ');
    const method = parts.next() orelse "";
    const target = parts.next() orelse "";
    const version = parts.next() orelse "";
    if (method.len == 0 or target.len == 0 or parts.next() != null) return .{ .bad = .{ .status = 400, .message = "malformed request line" } };
    const http11 = std.mem.eql(u8, version, "HTTP/1.1");
    if (!http11 and !std.mem.eql(u8, version, "HTTP/1.0")) return .{ .bad = .{ .status = 505, .message = "HTTP/1.0 or 1.1 only" } };
    var r: Request = .{ .method = method, .target = target, .path = target, .query = "", .keep_alive = http11 };
    if (std.mem.indexOfScalar(u8, target, '?')) |q| {
        r.path = target[0..q];
        r.query = target[q + 1 ..];
    }
    var chunked = false;
    while (lines.next()) |line| {
        if (headerValue(line, "host")) |v| {
            if (r.host != null) return .{ .bad = .{ .status = 400, .message = "more than one Host" } };
            r.host = v;
        } else if (headerValue(line, "origin")) |v| {
            r.origin = v;
        } else if (headerValue(line, "sec-fetch-site")) |v| {
            r.sec_fetch_site = v;
        } else if (headerValue(line, token_header)) |v| {
            if (r.token != null) return .{ .bad = .{ .status = 400, .message = "more than one token" } };
            r.token = v;
        } else if (headerValue(line, "content-length")) |v| {
            r.content_length = std.fmt.parseInt(usize, v, 10) catch return .{ .bad = .{ .status = 400, .message = "bad Content-Length" } };
        } else if (headerValue(line, "transfer-encoding")) |_| {
            chunked = true;
        } else if (headerValue(line, "connection")) |v| {
            if (containsIgnoreCase(v, "close")) r.keep_alive = false;
            if (containsIgnoreCase(v, "keep-alive")) r.keep_alive = true;
        }
    }
    if (chunked) return .{ .bad = .{ .status = 501, .message = "chunked request bodies are not supported" } };
    if (r.content_length > max_body) return .{ .bad = .{ .status = 413, .message = "request body too large" } };
    const total = end + 4 + r.content_length;
    if (buf.len < total) return .incomplete;
    r.body = buf[end + 4 .. total];
    return .{ .ok = .{ .request = r, .consumed = total } };
}

/// `Host` must name this server by loopback address or `localhost`.
fn hostAllowed(host: ?[]const u8, port: u16) bool {
    const h = host orelse return false;
    var buf: [32]u8 = undefined;
    const a = std.fmt.bufPrint(&buf, "127.0.0.1:{d}", .{port}) catch return false;
    if (std.mem.eql(u8, h, a)) return true;
    var buf2: [32]u8 = undefined;
    const b = std.fmt.bufPrint(&buf2, "localhost:{d}", .{port}) catch return false;
    return std.ascii.eqlIgnoreCase(h, b);
}

fn originAllowed(origin: ?[]const u8, port: u16) bool {
    const o = origin orelse return true; // not a browser, or same-origin GET
    var buf: [40]u8 = undefined;
    const a = std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{port}) catch return false;
    if (std.mem.eql(u8, o, a)) return true;
    var buf2: [40]u8 = undefined;
    const b = std.fmt.bufPrint(&buf2, "http://localhost:{d}", .{port}) catch return false;
    return std.ascii.eqlIgnoreCase(o, b);
}

const Server = struct {
    app: App,
    port: u16,
    token: []const u8,
    requests: u64 = 0,
};

fn handle(s: *Server, arena: std.mem.Allocator, r: Request) Response {
    const is_get = r.isGet();
    if (!hostAllowed(r.host, s.port)) return errorJson(arena, 403, "this server answers only Host 127.0.0.1:PORT or localhost:PORT");
    if (!is_get and !originAllowed(r.origin, s.port)) return errorJson(arena, 403, "cross-origin request refused");
    if (r.sec_fetch_site) |site| if (!is_get and std.mem.eql(u8, site, "cross-site")) return errorJson(arena, 403, "cross-site request refused");

    if (std.mem.startsWith(u8, r.path, "/api/")) {
        if (!tokenMatches(r.token, s.token)) return errorJson(arena, 401, "this server needs the access token in the URL the target printed (open that URL)");
        return s.app.handle(s.app.ctx, arena, r.path[5..], r);
    }
    const asset = assets.find(r.path) orelse return .{ .status = 404, .content_type = "text/plain; charset=utf-8", .body = "not found\n", .api = false };
    if (!is_get) return .{ .status = 405, .content_type = "text/plain; charset=utf-8", .body = "method not allowed\n", .api = false, .extra_headers = "Allow: GET, HEAD\r\n" };
    return .{ .content_type = asset.mime, .body = asset.gz, .gzip = true, .api = false };
}

fn logStatus(method: []const u8, target: []const u8, status: u16) void {
    // Never log the query of an API call in full; it is short anyway.
    if (status >= 400 and !std.mem.eql(u8, target, "/favicon.ico")) print("  {s} {s} -> {d}\n", .{ method, target[0..@min(target.len, 120)], status });
}

// ---------------------------------------------------------------------------
// Loop

pub fn run(app: App, options: Options) noreturn {
    const gpa = std.heap.c_allocator;
    var listener: Socket = -1;
    var port: u16 = 0;
    if (options.port) |p| {
        listener = listenOn(p) orelse {
            print("roc-star: cannot listen on 127.0.0.1:{d} (in use?)\n", .{p});
            app.shutdown(app.ctx);
            std.c._exit(2);
        };
        port = boundPort(listener) orelse p;
    } else {
        var attempt: u16 = 0;
        while (attempt < port_attempts) : (attempt += 1) {
            if (listenOn(preferred_port + attempt)) |fd| {
                listener = fd;
                port = preferred_port + attempt;
                break;
            }
        }
        if (listener < 0) {
            print("roc-star: cannot listen on 127.0.0.1:{d}-{d}\n", .{ preferred_port, preferred_port + port_attempts - 1 });
            std.c._exit(2);
        }
    }
    installSignals();
    var token_buf: [32]u8 = undefined;
    randomToken(&token_buf);
    var server: Server = .{ .app = app, .port = port, .token = &token_buf };

    var url_buf: [128]u8 = undefined;
    const url = if (app.initial_route.len == 0)
        std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}/#token={s}", .{ port, &token_buf }, 0) catch unreachable
    else
        std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}/#{s}?token={s}", .{ port, app.initial_route, &token_buf }, 0) catch unreachable;
    print("\nserving {s} at\n  {s}\n", .{ app.what, url });
    if (!assets.embedded) print("  the report app is not embedded in this platform build: the page says so\n", .{});
    print("  the token in the URL is this run's access key: only a page opened with it can use the server\n", .{});
    print("  Ctrl-C stops the server and everything it started\n", .{});
    if (options.open_browser) openBrowser(url);

    var conns: std.ArrayList(Conn) = .empty;
    var pollfds: std.ArrayList(PollFd) = .empty;
    var job_fds: std.ArrayList(c_int) = .empty;
    var request_arena: std.heap.ArenaAllocator = .init(gpa);
    var chunk: [16384]u8 = undefined;

    while (!@atomicLoad(bool, &stop_requested, .acquire)) {
        pollfds.clearRetainingCapacity();
        job_fds.clearRetainingCapacity();
        pollfds.append(gpa, .{ .fd = listener, .events = readable, .revents = 0 }) catch break;
        for (conns.items) |c| pollfds.append(gpa, .{ .fd = c.fd, .events = if (c.sending()) writable else if (c.waiting == null) readable else 0, .revents = 0 }) catch break;
        app.fds(app.ctx, &job_fds, gpa);
        for (job_fds.items) |fd| pollfds.append(gpa, .{ .fd = fd, .events = readable, .revents = 0 }) catch break;
        // Wake at least every 100 ms: a child's exit closes its pipes, but a
        // deadline or a waiting answer needs a look of its own.
        const poll = if (native.windows) win32.WSAPoll else std.c.poll;
        const n = poll(pollfds.items.ptr, @intCast(pollfds.items.len), if (native.windows) 10 else 100);
        if (n < 0) {
            if (!native.windows and std.c.errno(n) == .INTR) continue;
            break;
        }
        app.tick(app.ctx);
        const now = nowNs();
        if (pollfds.items[0].revents & readable != 0) {
            const fd = if (native.windows) win32.star_accept(listener) else std.c.accept(listener, null, null);
            if (fd >= 0) {
                if (conns.items.len >= max_connections) {
                    _ = closeSocket(fd);
                } else {
                    if (!prepareConnection(fd)) {
                        _ = closeSocket(fd);
                    } else conns.append(gpa, .{ .fd = fd, .last_ns = now }) catch {
                        _ = closeSocket(fd);
                    };
                }
            }
        }
        // Read and answer. Iterate backwards so closing removes safely.
        var i: usize = conns.items.len;
        while (i > 0) {
            i -= 1;
            const pi = i + 1;
            const c = &conns.items[i];
            var keep = true;
            if (c.sending()) {
                keep = c.flush(gpa, now);
            } else if (c.waiting) |w| {
                _ = request_arena.reset(.retain_capacity);
                if (app.later(app.ctx, request_arena.allocator(), w.ticket)) |response| {
                    keep = respond(gpa, c, w.head_only, w.keep_alive, response);
                    c.waiting = null;
                    const rest = c.buf.items.len - w.consumed;
                    std.mem.copyForwards(u8, c.buf.items[0..rest], c.buf.items[w.consumed..]);
                    c.buf.items.len = rest;
                    c.started_ns = if (rest > 0) nowNs() else 0;
                    c.last_ns = nowNs();
                }
            } else if (pi < pollfds.items.len and pollfds.items[pi].fd == c.fd and pollfds.items[pi].revents != 0) {
                switch (receiveSome(c.fd, &chunk)) {
                    .blocked => {},
                    .closed => keep = false,
                    .bytes => |got| {
                        if (c.started_ns == 0) c.started_ns = now;
                        c.last_ns = now;
                        c.buf.appendSlice(gpa, chunk[0..got]) catch {
                            keep = false;
                        };
                    },
                }
            }
            // Answer every complete request in the buffer (pipelining).
            while (keep and c.waiting == null and !c.sending() and c.buf.items.len > 0) {
                _ = request_arena.reset(.retain_capacity);
                const arena = request_arena.allocator();
                switch (parseRequest(c.buf.items)) {
                    .incomplete => break,
                    .bad => |b| {
                        keep = respond(gpa, c, false, false, errorJson(arena, b.status, b.message));
                        break;
                    },
                    .ok => |ok| {
                        server.requests += 1;
                        const head_only = std.mem.eql(u8, ok.request.method, "HEAD");
                        const response = handle(&server, arena, ok.request);
                        if (response.later) |ticket| {
                            c.waiting = .{ .ticket = ticket, .head_only = head_only, .keep_alive = ok.request.keep_alive, .consumed = ok.consumed };
                            break;
                        }
                        logStatus(ok.request.method, ok.request.path, response.status);
                        keep = respond(gpa, c, head_only, ok.request.keep_alive, response);
                        const rest = c.buf.items.len - ok.consumed;
                        std.mem.copyForwards(u8, c.buf.items[0..rest], c.buf.items[ok.consumed..]);
                        c.buf.items.len = rest;
                        c.started_ns = if (rest > 0) nowNs() else 0;
                        c.last_ns = nowNs();
                    },
                }
            }
            if (keep and c.waiting == null and !c.sending()) {
                const t = nowNs();
                if (c.started_ns != 0 and t - c.started_ns > request_timeout_ns) {
                    keep = respond(gpa, c, false, false, errorJson(request_arena.allocator(), 408, "request timed out"));
                } else if (c.started_ns == 0 and t - c.last_ns > idle_timeout_ns) keep = false;
            }
            if (!keep) {
                c.deinit(gpa);
                _ = conns.swapRemove(i);
            }
        }
    }
    app.shutdown(app.ctx);
    killGroups();
    for (conns.items) |c| _ = closeSocket(c.fd);
    _ = closeSocket(listener);
    print("\nstopped serving ({d} requests); nothing it started is still running\n", .{server.requests});
    std.c._exit(0);
}

pub fn napMs(ms: u64) void {
    if (native.windows) return native.Sleep(@intCast(ms));
    const ts: std.c.timespec = .{ .sec = 0, .nsec = @intCast(ms * std.time.ns_per_ms) };
    _ = std.c.nanosleep(&ts, null);
}

test "request parsing" {
    const r = parseRequest("GET /api/input?name=a%2Fb HTTP/1.1\r\nHost: 127.0.0.1:8270\r\nX-Roc-Star-Token: abc\r\nConnection: close\r\n\r\n");
    try std.testing.expect(r == .ok);
    try std.testing.expectEqualStrings("/api/input", r.ok.request.path);
    try std.testing.expectEqualStrings("abc", r.ok.request.token.?);
    try std.testing.expect(!r.ok.request.keep_alive);
    try std.testing.expect(parseRequest("GET / HTTP/1.1\r\nHost: x") == .incomplete);
    try std.testing.expect(parseRequest("GET / HTTP/2\r\n\r\n") == .bad);
    try std.testing.expect(parseRequest("POST / HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n") == .bad);
    try std.testing.expect(parseRequest("GET / HTTP/1.1\r\nX-Roc-Star-Token: a\r\nX-Roc-Star-Token: b\r\n\r\n") == .bad);
    const post = parseRequest("POST /api/profile HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\n\r\n{}GET");
    try std.testing.expect(post == .ok);
    try std.testing.expectEqualStrings("{}", post.ok.request.body);
    try std.testing.expectEqual(@as(usize, 60), post.ok.consumed);
}

test "host, origin and token checks" {
    try std.testing.expect(hostAllowed("127.0.0.1:8270", 8270));
    try std.testing.expect(hostAllowed("LOCALHOST:8270", 8270));
    try std.testing.expect(!hostAllowed("127.0.0.1:8271", 8270));
    try std.testing.expect(!hostAllowed("evil.example:8270", 8270));
    try std.testing.expect(!hostAllowed(null, 8270));
    try std.testing.expect(originAllowed(null, 8270));
    try std.testing.expect(originAllowed("http://localhost:8270", 8270));
    try std.testing.expect(!originAllowed("http://evil.example", 8270));
    try std.testing.expect(!originAllowed("null", 8270));
    try std.testing.expect(tokenMatches("0123abcd", "0123abcd"));
    try std.testing.expect(!tokenMatches("0123abce", "0123abcd"));
    try std.testing.expect(!tokenMatches("0123abc", "0123abcd"));
    try std.testing.expect(!tokenMatches(null, "0123abcd"));
}

test "every /api/ request needs the token" {
    const Fake = struct {
        fn h(_: *anyopaque, arena: std.mem.Allocator, _: []const u8, _: Request) Response {
            return .{ .body = writeJson(arena, .{ .ok = true }) };
        }
        fn later(_: *anyopaque, _: std.mem.Allocator, _: u32) ?Response {
            return null;
        }
        fn tick(_: *anyopaque) void {}
        fn fds(_: *anyopaque, _: *std.ArrayList(c_int), _: std.mem.Allocator) void {}
    };
    var dummy: u8 = 0;
    var s: Server = .{ .app = .{ .ctx = &dummy, .handle = Fake.h, .later = Fake.later, .tick = Fake.tick, .fds = Fake.fds, .shutdown = Fake.tick, .what = "" }, .port = 8270, .token = "feedface" };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base: Request = .{ .method = "GET", .target = "/api/info", .path = "/api/info", .query = "", .host = "127.0.0.1:8270", .keep_alive = true };
    try std.testing.expectEqual(@as(u16, 401), handle(&s, arena, base).status);
    var wrong = base;
    wrong.token = "feedfacf";
    try std.testing.expectEqual(@as(u16, 401), handle(&s, arena, wrong).status);
    var right = base;
    right.token = "feedface";
    try std.testing.expectEqual(@as(u16, 200), handle(&s, arena, right).status);
    var evil = right;
    evil.method = "POST";
    evil.origin = "http://evil.example";
    try std.testing.expectEqual(@as(u16, 403), handle(&s, arena, evil).status);
    var page = base;
    page.path = "/";
    try std.testing.expectEqual(@as(u16, 200), handle(&s, arena, page).status);
}

test "a client that does not read its answer makes nobody wait" {
    const gpa = std.testing.allocator;
    const client = struct {
        extern "ws2_32" fn socket(family: c_int, kind: c_int, protocol: c_int) callconv(.winapi) Socket;
        extern "ws2_32" fn connect(fd: Socket, name: *const std.c.sockaddr.in, len: c_int) callconv(.winapi) c_int;
    };
    const listener = listenOn(0) orelse return error.CannotListen;
    defer _ = closeSocket(listener);
    // The port that was asked for is 0, and the one to open is another.
    const port = boundPort(listener).?;
    try std.testing.expect(port != 0);

    const addr: std.c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f00_0001) };
    const peer: Socket = if (native.windows) client.socket(AF_INET, SOCK_STREAM, 0) else std.c.socket(AF_INET, SOCK_STREAM, 0);
    defer _ = closeSocket(peer);
    try std.testing.expectEqual(@as(c_int, 0), if (native.windows) client.connect(peer, &addr, @sizeOf(std.c.sockaddr.in)) else std.c.connect(peer, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)));
    const fd = if (native.windows) win32.star_accept(listener) else std.c.accept(listener, null, null);
    try std.testing.expect(fd >= 0 and prepareConnection(fd));
    var conn: Conn = .{ .fd = fd, .last_ns = nowNs() };
    defer conn.deinit(gpa);

    const body = try gpa.alloc(u8, 32 << 20);
    defer gpa.free(body);
    for (body, 0..) |*byte, i| byte.* = @truncate(i *% 31);
    const started = nowNs();
    try std.testing.expect(respond(gpa, &conn, false, true, .{ .body = body }));
    try std.testing.expect(nowNs() - started < send_timeout_ns / 2);
    try std.testing.expect(conn.sending());
    // It is given up when it takes nothing for too long, and not before.
    try std.testing.expect(conn.flush(gpa, conn.last_ns + send_timeout_ns));
    try std.testing.expect(!conn.flush(gpa, conn.last_ns + send_timeout_ns + 1));

    // A client that is only slow gets the whole answer.
    try std.testing.expect(prepareConnection(peer));
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var chunk: [1 << 16]u8 = undefined;
    while (conn.sending() or got.items.len < body.len) {
        try std.testing.expect(nowNs() - started < 60 * std.time.ns_per_s);
        try std.testing.expect(conn.flush(gpa, nowNs()));
        while (true) switch (receiveSome(peer, &chunk)) {
            .bytes => |n| try got.appendSlice(gpa, chunk[0..n]),
            .blocked => break,
            .closed => return error.ConnectionClosed,
        };
    }
    try std.testing.expect(std.mem.endsWith(u8, got.items, body));
}

test "a hangup that nohup ignores stays ignored" {
    if (native.windows) return error.SkipZigTest;
    const now = struct {
        fn action() std.c.Sigaction {
            var found: std.c.Sigaction = undefined;
            _ = std.c.sigaction(.HUP, null, &found);
            return found;
        }
    };
    const before = now.action();
    defer _ = std.c.sigaction(.HUP, &before, null);
    var stop: std.c.Sigaction = .{ .handler = .{ .handler = &onSignal }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&stop.mask);
    var set = stop;
    set.handler = .{ .handler = std.c.SIG.IGN };
    _ = std.c.sigaction(.HUP, &set, null);
    onHangup(&stop);
    try std.testing.expectEqual(std.c.SIG.IGN, now.action().handler.handler);
    set.handler = .{ .handler = std.c.SIG.DFL };
    _ = std.c.sigaction(.HUP, &set, null);
    onHangup(&stop);
    try std.testing.expectEqual(stop.handler.handler, now.action().handler.handler);
}

test "percent decoding" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("a/b c", try percentDecode(arena_state.allocator(), "a%2Fb+c"));
    try std.testing.expectError(error.BadEscape, percentDecode(arena_state.allocator(), "a%2"));
}

test "a job's result arrives over its pipe and a cancelled one is reaped" {
    const gpa = std.testing.allocator;
    if (native.windows) {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var job: Job = .{};
        try job.exec(arena, &.{ "cmd.exe", "/c", "echo hello from the child" }, &.{});
        var turns: usize = 0;
        while (!job.finished() and turns < 500) : (turns += 1) {
            job.poll(gpa);
            napMs(5);
        }
        try std.testing.expect(job.succeeded());
        try std.testing.expect(std.mem.indexOf(u8, job.out.items, "hello from the child") != null);
        job.deinit(gpa);

        var hung: Job = .{};
        try hung.exec(arena, &.{ "cmd.exe", "/c", "ping -n 30 127.0.0.1 >nul" }, &.{});
        hung.poll(gpa);
        try std.testing.expect(hung.running());
        hung.cancel();
        turns = 0;
        while (!hung.finished() and turns < 500) : (turns += 1) {
            hung.poll(gpa);
            napMs(5);
        }
        try std.testing.expect(hung.finished() and !hung.succeeded() and hung.cancelled);
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings("was cancelled", hung.outcome(&buf));
        hung.deinit(gpa);

        var timed: Job = .{};
        try timed.exec(arena, &.{ "cmd.exe", "/c", "ping -n 30 127.0.0.1 >nul" }, &.{});
        timed.deadline_ns = timed.started_ns + 50 * std.time.ns_per_ms;
        turns = 0;
        while (!timed.finished() and turns < 500) : (turns += 1) {
            timed.poll(gpa);
            napMs(5);
        }
        try std.testing.expect(timed.finished() and !timed.succeeded() and timed.timed_out);
        try std.testing.expectEqualStrings("was stopped at its deadline", timed.outcome(&buf));
        timed.deinit(gpa);
        return;
    }
    const Child = struct {
        fn write(_: *anyopaque, fd: c_int) noreturn {
            writeFd(fd, "hello from the child");
            std.c._exit(0);
        }
        fn hang(_: *anyopaque, _: c_int) noreturn {
            while (true) napMs(100);
        }
    };
    var dummy: u8 = 0;
    var job: Job = .{};
    try job.fork(Child.write, &dummy);
    var turns: usize = 0;
    while (!job.finished() and turns < 500) : (turns += 1) {
        job.poll(gpa);
        napMs(2);
    }
    try std.testing.expect(job.succeeded());
    try std.testing.expectEqualStrings("hello from the child", job.out.items);
    job.deinit(gpa);

    var hung: Job = .{};
    try hung.fork(Child.hang, &dummy);
    hung.poll(gpa);
    try std.testing.expect(hung.running());
    hung.cancel();
    turns = 0;
    while (!hung.finished() and turns < 500) : (turns += 1) {
        hung.poll(gpa);
        napMs(2);
    }
    try std.testing.expect(hung.finished() and !hung.succeeded() and hung.cancelled);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("was cancelled", hung.outcome(&buf));
    hung.deinit(gpa);
}
