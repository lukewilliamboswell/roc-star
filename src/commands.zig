//! Turns an argument list into the text of a command that a person or an agent
//! can run unchanged. Every command that roc-star prints, writes into a report
//! or sends to the dashboard is built here, so quoting is right in one place.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const Shell = enum { sh, powershell };

/// The shells that a recording made on this host offers its commands in.
pub const host_shells: []const Shell = if (builtin.os.tag == .windows) &.{ .sh, .powershell } else &.{.sh};

/// The commands of a target. A word that is not here is refused.
pub const target_commands = [_][]const u8{
    "run",      "check",         "accept",  "explore", "examples", "show",  "replay", "validate", "measure", "retain",
    "minimize", "reduce-corpus", "profile", "cost",    "bench",    "suite", "report", "serve",    "raw",     "help",
};

/// `argv` as one line for `shell_`. The first argument is the program.
pub fn text(arena: Allocator, shell_: Shell, argv: []const []const u8) []const u8 {
    return render(arena, shell_, argv, builtin.os.tag == .windows) catch "(out of memory)";
}

/// `argv` for the shell this process was started from.
pub fn line(arena: Allocator, argv: []const []const u8) []const u8 {
    return text(arena, currentShell(), argv);
}

/// As `text`, for a host that is Windows or not.
pub fn render(arena: Allocator, shell_: Shell, argv: []const []const u8, windows: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (shell_) {
        .sh => {
            // Git Bash rewrites arguments that look like POSIX paths before it
            // starts a Windows program, which would change a target's name.
            if (windows and argv.len > 1) for (argv[1..]) |arg| if (msysRewrites(arg)) {
                try out.appendSlice(arena, "MSYS2_ARG_CONV_EXCL='*' ");
                break;
            };
            for (argv, 0..) |arg, i| {
                if (i > 0) try out.append(arena, ' ');
                try shWord(arena, &out, arg);
            }
        },
        .powershell => {
            // PowerShell before 7.3 does not escape a double quote, drops an
            // empty argument and lets a final backslash escape its closing
            // quote. Such an argument is sent already escaped, in a block that
            // makes a later PowerShell pass it the same way.
            const escaped = for (argv, 0..) |arg, i| {
                if (i > 0 and powershellMangles(arg)) break true;
            } else false;
            if (escaped) try out.appendSlice(arena, "& { $PSNativeCommandArgumentPassing='Legacy'; ");
            for (argv, 0..) |arg, i| {
                if (i > 0) try out.append(arena, ' ');
                if (i == 0 and !plainPowershell(arg)) try out.appendSlice(arena, "& ");
                try powershellWord(arena, &out, if (i > 0 and powershellMangles(arg)) try windowsWord(arena, arg) else arg);
            }
            if (escaped) try out.appendSlice(arena, " }");
        },
    }
    return out.items;
}

fn shWord(arena: Allocator, out: *std.ArrayList(u8), arg: []const u8) !void {
    const plain = arg.len > 0 and for (arg) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_./=:,+-@%", c) == null) break false;
    } else true;
    if (plain) return out.appendSlice(arena, arg);
    try out.append(arena, '\'');
    for (arg) |c| {
        if (c == '\'') try out.appendSlice(arena, "'\\''") else try out.append(arena, c);
    }
    try out.append(arena, '\'');
}

/// Whether Git Bash may take part of `arg` for a POSIX path: a slash that
/// does not continue a relative path or follow a drive letter.
fn msysRewrites(arg: []const u8) bool {
    for (arg, 0..) |c, i| {
        if (c != '/') continue;
        if (i == 0) return true;
        const before = arg[i - 1];
        if (before == ':' and i >= 2 and std.ascii.isAlphabetic(arg[i - 2]) and (i == 2 or arg[i - 3] == '=')) continue;
        if (!std.ascii.isAlphanumeric(before) and std.mem.indexOfScalar(u8, "._-/\\", before) == null) return true;
    }
    return false;
}

fn powershellMangles(arg: []const u8) bool {
    if (arg.len == 0) return true;
    if (std.mem.indexOfScalar(u8, arg, '"') != null) return true;
    return arg[arg.len - 1] == '\\' and std.mem.indexOfAny(u8, arg, " \t") != null;
}

/// Words that PowerShell reads as they are. It splits `-a.b` in two and makes
/// a list of `a,b`, so a dot after a dash and every comma need quotes.
fn plainPowershell(arg: []const u8) bool {
    if (arg.len == 0) return false;
    // A number with a suffix such as 1kb is evaluated.
    if (std.ascii.isDigit(arg[0])) return false;
    for (arg) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_-=/", c) != null) continue;
        if (arg[0] != '-' and std.mem.indexOfScalar(u8, "\\.:", c) != null) continue;
        return false;
    }
    return true;
}

fn powershellWord(arena: Allocator, out: *std.ArrayList(u8), arg: []const u8) !void {
    if (plainPowershell(arg)) return out.appendSlice(arena, arg);
    try out.append(arena, '\'');
    var i: usize = 0;
    while (i < arg.len) {
        // PowerShell ends a string at a typographic single quote too.
        const curly = i + 2 < arg.len and arg[i] == 0xE2 and arg[i + 1] == 0x80 and arg[i + 2] >= 0x98 and arg[i + 2] <= 0x9B;
        const quote = arg[i..][0..if (curly) 3 else 1];
        if (curly or arg[i] == '\'') try out.appendSlice(arena, quote);
        try out.appendSlice(arena, quote);
        i += quote.len;
    }
    try out.append(arena, '\'');
}

/// One argument in the form that Windows programs parse their command line by.
fn windowsWord(arena: Allocator, arg: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    var slashes: usize = 0;
    for (arg) |c| {
        if (c == '\\') {
            slashes += 1;
        } else {
            if (c == '"') try out.appendNTimes(arena, '\\', slashes + 1);
            slashes = 0;
        }
        try out.append(arena, c);
    }
    try out.appendNTimes(arena, '\\', slashes);
    try out.append(arena, '"');
    return out.items;
}

/// `--target=NAME` as one unquoted argument.
pub fn targetOption(arena: Allocator, name: []const u8) []const u8 {
    return std.fmt.allocPrint(arena, "--target={s}", .{name}) catch "--target=";
}

/// Where to build the next version of `exe`, so the running program is not
/// replaced in place: `app-next`, then `app-next2`. Windows starts only a file
/// that keeps its `.exe`.
pub fn nextBuild(arena: Allocator, exe: []const u8) []const u8 {
    const stem = if (std.ascii.endsWithIgnoreCase(exe, ".exe")) exe[0 .. exe.len - 4] else exe;
    const suffix = exe[stem.len..];
    const digits = std.mem.trimEnd(u8, stem, "0123456789");
    if (std.mem.endsWith(u8, digits, "-next")) {
        const number = std.fmt.parseInt(u32, stem[digits.len..], 10) catch 1;
        return std.fmt.allocPrint(arena, "{s}{d}{s}", .{ digits, number +| 1, suffix }) catch exe;
    }
    return std.fmt.allocPrint(arena, "{s}-next{s}", .{ stem, suffix }) catch exe;
}

/// The command that builds the next version of `exe` from `app`.
pub fn rebuild(arena: Allocator, fuzz: bool, app: []const u8, exe: []const u8) []const u8 {
    const output = std.fmt.allocPrint(arena, "--output={s}", .{nextBuild(arena, exe)}) catch "--output=";
    return line(arena, &.{ "roc", "build", if (fuzz) "--fuzz" else "--debug", app, output });
}

var detected: ?Shell = if (builtin.is_test) .sh else null;

/// The shell that started this process: PowerShell or a POSIX shell such as
/// Git Bash on Windows, and always a POSIX shell elsewhere.
pub fn currentShell() Shell {
    if (detected) |known| return known;
    const found: Shell = if (builtin.os.tag == .windows) toolhelp.parentShell() else .sh;
    detected = found;
    return found;
}

const toolhelp = struct {
    const Entry = extern struct {
        size: u32 = @sizeOf(Entry),
        usage: u32 = 0,
        process: u32 = 0,
        heap: usize = 0,
        module: u32 = 0,
        threads: u32 = 0,
        parent: u32 = 0,
        priority: i32 = 0,
        flags: u32 = 0,
        name: [260]u16 = undefined,
    };
    extern "kernel32" fn CreateToolhelp32Snapshot(u32, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn Process32FirstW(*anyopaque, *Entry) callconv(.winapi) c_int;
    extern "kernel32" fn Process32NextW(*anyopaque, *Entry) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

    fn parentShell() Shell {
        const snapshot = CreateToolhelp32Snapshot(2, 0) orelse return .powershell;
        if (@intFromPtr(snapshot) == std.math.maxInt(usize)) return .powershell;
        defer _ = CloseHandle(snapshot);
        var process = GetCurrentProcessId();
        // The nearest ancestor that is a shell; the limit ends a cycle made by
        // a process id that was used again.
        for (0..16) |_| {
            const own = find(snapshot, process) orelse return .powershell;
            const parent = find(snapshot, own.parent) orelse return .powershell;
            if (named(&parent, &.{ "bash.exe", "sh.exe", "zsh.exe", "dash.exe", "fish.exe" })) return .sh;
            if (named(&parent, &.{ "powershell.exe", "pwsh.exe" })) return .powershell;
            process = own.parent;
        }
        return .powershell;
    }

    fn find(snapshot: *anyopaque, process: u32) ?Entry {
        var entry: Entry = .{};
        var more = Process32FirstW(snapshot, &entry);
        while (more != 0) : (more = Process32NextW(snapshot, &entry)) {
            if (entry.process == process) return entry;
        }
        return null;
    }

    fn named(entry: *const Entry, names: []const []const u8) bool {
        for (names) |name| {
            const same = for (name, 0..) |c, i| {
                if (entry.name[i] > 127 or std.ascii.toLower(@intCast(entry.name[i])) != c) break false;
            } else entry.name[name.len] == 0;
            if (same) return true;
        }
        return false;
    }
};

fn expectText(expected: []const u8, shell_: Shell, windows: bool, argv: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(expected, try render(arena.allocator(), shell_, argv, windows));
}

test "a POSIX shell command quotes only what it must" {
    try expectText("./app replay db.sqlite --finding=3", .sh, false, &.{ "./app", "replay", "db.sqlite", "--finding=3" });
    try expectText("'./my app' '--target=it'\\''s $HOME \"x\"' ''", .sh, false, &.{ "./my app", "--target=it's $HOME \"x\"", "" });
}

test "Git Bash is told not to rewrite names that look like paths" {
    try expectText("MSYS2_ARG_CONV_EXCL='*' C:/app.exe --target=/dev/x", .sh, true, &.{ "C:/app.exe", "--target=/dev/x" });
    try expectText("/app --target=/dev/x", .sh, false, &.{ "/app", "--target=/dev/x" });
    try expectText("C:/app.exe replay C:/a/b.sqlite --output=C:/x ./y", .sh, true, &.{ "C:/app.exe", "replay", "C:/a/b.sqlite", "--output=C:/x", "./y" });
}

test "a PowerShell command calls a quoted program and doubles quotes" {
    try expectText("C:\\a\\app.exe replay C:\\a\\r.sqlite --finding=3", .powershell, true, &.{ "C:\\a\\app.exe", "replay", "C:\\a\\r.sqlite", "--finding=3" });
    try expectText("& 'C:\\my app\\app.exe' '--target=it''s $x' '--keep-cost=allocs:90' '--a=1,2'", .powershell, true, &.{ "C:\\my app\\app.exe", "--target=it's $x", "--keep-cost=allocs:90", "--a=1,2" });
    try expectText("& 'a b' '\u{2019}\u{2019}'", .powershell, true, &.{ "a b", "\u{2019}" });
}

test "PowerShell passes an argument with a double quote already escaped" {
    try expectText("& { $PSNativeCommandArgumentPassing='Legacy'; app.exe --finding=1 '\"--target=say \\\"hi\\\"\"' --agent }", .powershell, true, &.{ "app.exe", "--finding=1", "--target=say \"hi\"", "--agent" });
    try expectText("& { $PSNativeCommandArgumentPassing='Legacy'; app.exe '\"\"' '\"a b\\\\\"' }", .powershell, true, &.{ "app.exe", "", "a b\\" });
}

test "the next build keeps the extension that Windows needs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("./app-next", nextBuild(a, "./app"));
    try std.testing.expectEqualStrings("./app-next2", nextBuild(a, "./app-next"));
    try std.testing.expectEqualStrings("./app-next3", nextBuild(a, "./app-next2"));
    try std.testing.expectEqualStrings("C:\\x\\app-next.exe", nextBuild(a, "C:\\x\\app.exe"));
    try std.testing.expectEqualStrings("app-next2.EXE", nextBuild(a, "app-next.EXE"));
    try std.testing.expectEqualStrings("app2-next", nextBuild(a, "app2"));
}
