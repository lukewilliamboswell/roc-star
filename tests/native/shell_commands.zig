//! Runs the text that commands.zig builds, unchanged and from an empty
//! directory, in every shell of this host. The program is its own child: with
//! `--echo` it writes its arguments, which must be the ones the text was made
//! from.
const std = @import("std");
const builtin = @import("builtin");
const commands = @import("commands");

const names = [_][]const u8{
    "plain",                "two words",           "it's a parser",       "say \"hi\"",
    "costs $HOME and $(x)", "`tick` & <pipe> |",   "enc/dec",             "/leading/slash",
    "json: /a:/b",          "-dash",               "100% \u{2192} ok",    "curly \u{2019} quote",
    "trailing \\",          "back\\slash \\\"q\"", "comma, semi; hash #", "star * ? [a] {b} ~",
    "!bang @at",            "",                    "1kb",                 "a.b,c",
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len > 1 and std.mem.eql(u8, args[1], "--echo")) {
        var out: std.ArrayList(u8) = .empty;
        for (args[2..]) |arg| {
            try out.appendSlice(arena, arg);
            try out.append(arena, 0);
        }
        try std.Io.File.stdout().writeStreamingAll(init.io, out.items);
        return;
    }
    // A folder and file name that need quoting too.
    const cwd = std.Io.Dir.cwd();
    const home = "zig-out-shell-commands";
    const folder = home ++ "/it's a $folder";
    cwd.deleteTree(init.io, home) catch {};
    try cwd.createDirPath(init.io, folder);
    defer cwd.deleteTree(init.io, home) catch {};
    const empty = home ++ "/empty";
    try cwd.createDirPath(init.io, empty);
    const self = try std.process.executablePathAlloc(init.io, arena);
    const program_name = if (builtin.os.tag == .windows) "a program.exe" else "a program";
    try cwd.copyFile(self, cwd, folder ++ "/" ++ program_name, init.io, .{ .permissions = .executable_file });
    const root = try std.process.currentPathAlloc(init.io, arena);
    const program = try std.fs.path.join(arena, &.{ root, home, "it's a $folder", program_name });
    const where = try std.fs.path.join(arena, &.{ root, empty });

    var ran: usize = 0;
    var failed = false;
    for ([_]struct { shell: commands.Shell, argv: []const []const u8 }{
        .{ .shell = .sh, .argv = if (builtin.os.tag == .windows) &.{ "C:\\Program Files\\Git\\bin\\bash.exe", "-c" } else &.{ "sh", "-c" } },
        .{ .shell = .powershell, .argv = &.{ "powershell.exe", "-NoProfile", "-Command" } },
        .{ .shell = .powershell, .argv = &.{ "pwsh", "-NoProfile", "-Command" } },
    }) |case| {
        if (case.shell == .powershell and builtin.os.tag != .windows) continue;
        for (names) |name| {
            const wanted = [_][]const u8{ "replay", commands.targetOption(arena, name), name, "--finding=3", "last" };
            const text = commands.text(arena, case.shell, &(.{ program, "--echo" } ++ wanted));
            const result = std.process.run(arena, init.io, .{
                .argv = try std.mem.concat(arena, []const u8, &.{ case.argv, &.{text} }),
                .cwd = .{ .path = where },
            }) catch |err| switch (err) {
                // PowerShell 7 is an addition to Windows.
                error.FileNotFound => if (std.mem.eql(u8, case.argv[0], "pwsh")) break else return err,
                else => return err,
            };
            var expected: std.ArrayList(u8) = .empty;
            for (wanted) |arg| {
                try expected.appendSlice(arena, arg);
                try expected.append(arena, 0);
            }
            ran += 1;
            if (std.mem.eql(u8, expected.items, result.stdout)) continue;
            failed = true;
            std.debug.print("{s} changed the arguments of\n  {s}\n  expected {f}\n  received {f}\n  {s}\n", .{ case.argv[0], text, std.ascii.hexEscape(expected.items, .lower), std.ascii.hexEscape(result.stdout, .lower), result.stderr });
        }
    }
    if (failed) std.process.exit(1);
    std.debug.print("{d} commands ran unchanged in the shells of this host\n", .{ran});
}
