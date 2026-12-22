//! The source files of a build, as Roc's debug information names them.
//!
//! A newer compiler names a file by its path in the program (`main.roc`,
//! `platform/main.roc`, `<roc-packages>/HASH/Json.roc`) and may state the MD5
//! of the source it read. An older one gives the bare module name (`main`),
//! which an application and its platform often share. Which it is shows in
//! each entry: a path ends in `.roc`.
//!
//! Everything else in the profiler calls a file by its `label`, which no other
//! file of the build has and which a person can read.
const std = @import("std");
const origins = @import("origins.zig");
const Allocator = std.mem.Allocator;

pub const Digest = [16]u8;

pub const File = struct {
    /// The path in the program, or the module name an older compiler gives.
    path: []const u8,
    /// MD5 of the source as the compiler read it (see `digestOf`).
    md5: ?Digest = null,
    /// The module name: no folder, no `.roc`.
    base: []const u8,
    /// Set by `place`.
    label: []const u8 = "",
    /// Whose the file is, when its path says so.
    origin: ?origins.Origin = null,

    pub fn init(entry: []const u8, md5: ?Digest) File {
        const new = isPath(entry);
        return .{ .path = if (new) entry else baseOf(entry), .md5 = if (new) md5 else null, .base = baseOf(entry) };
    }

    pub fn hasPath(f: *const File) bool {
        return isPath(f.path);
    }

    /// The end of the file's path on disk, as far as the build says: without
    /// `..` and without a name in angle brackets.
    pub fn onDisk(f: *const File) []const u8 {
        if (inside(f.path, "<roc-packages>")) |rest| return rest;
        if (f.path[0] == '<') return std.fs.path.basenamePosix(f.path);
        var rest = f.path;
        while (std.mem.startsWith(u8, rest, "../")) rest = rest[3..];
        return rest;
    }
};

pub const Files = std.StringArrayHashMapUnmanaged(File);

fn isPath(entry: []const u8) bool {
    return std.mem.endsWith(u8, entry, ".roc");
}

/// "./Fuzz" -> "Fuzz"; "/abs/path/Fuzz.roc" -> "Fuzz".
fn baseOf(entry: []const u8) []const u8 {
    const name = if (std.mem.lastIndexOfScalar(u8, entry, '/')) |at| entry[at + 1 ..] else entry;
    return if (isPath(name)) name[0 .. name.len - 4] else name;
}

fn inside(path: []const u8, folder: []const u8) ?[]const u8 {
    return if (path.len > folder.len and std.mem.startsWith(u8, path, folder) and path[folder.len] == '/') path[folder.len + 1 ..] else null;
}

/// The path of a line table's entry. The compile unit's own file keeps its
/// whole path in the name; the others are split into a folder and a name.
pub fn join(a: Allocator, directory: []const u8, name: []const u8) ![]const u8 {
    var folder = directory;
    while (std.mem.startsWith(u8, folder, "./")) folder = folder[2..];
    if (std.mem.eql(u8, folder, ".")) folder = "";
    var file = name;
    while (std.mem.startsWith(u8, file, "./")) file = file[2..];
    if (folder.len == 0 or std.mem.startsWith(u8, file, "/")) return file;
    return std.fmt.allocPrint(a, "{s}/{s}", .{ folder, file });
}

/// MD5 of a source as the compiler reads it: with LF line endings.
pub fn digestOf(text: []const u8) Digest {
    var md5: std.crypto.hash.Md5 = .init(.{});
    var rest = text;
    while (std.mem.indexOf(u8, rest, "\r\n")) |at| {
        md5.update(rest[0..at]);
        rest = rest[at + 1 ..];
    }
    md5.update(rest);
    var digest: Digest = undefined;
    md5.final(&digest);
    return digest;
}

fn folderOf(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |at| path[0..at] else "";
}

/// Gives every file its label and, where its path tells, its origin.
/// `platform_main` is the path of the platform's `main.roc`, when known, and
/// `platform_package` the package-cache folder of the package it uses.
pub fn place(a: Allocator, files: *Files, platform_main: ?[]const u8, platform_package: []const u8) !void {
    const platform: ?[]const u8 = if (platform_main) |path| folderOf(path) else null;
    var labels: std.StringHashMapUnmanaged(void) = .empty;
    // The compiler's own first, then the application's, which keep the plain
    // names, then the platform's and the packages'.
    for (0..3) |turn| for (files.values()) |*f| {
        const package = inside(f.path, "<roc-packages>");
        const builtin = inside(f.path, "<roc-builtin>") != null;
        const compilers = inside(f.path, "<roc-platform>");
        const lost = inside(f.path, "<roc-module>");
        const bracketed = f.path.len > 0 and f.path[0] == '<';
        // Beside a platform's file in the root file's folder may be either's.
        const platforms = platform != null and platform.?.len > 0 and f.hasPath() and std.mem.eql(u8, folderOf(f.path), platform.?);
        const its_turn: usize = if (builtin or !f.hasPath()) 0 else if (!bracketed and !platforms) 1 else 2;
        if (its_turn != turn) continue;
        const short = if (bracketed) f.base else f.path[0 .. f.path.len - @as(usize, if (f.hasPath()) 4 else 0)];
        const hash = if (package orelse lost) |rest| rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len] else "";
        const mark = hash[0..@min(hash.len, 8)];
        const plain: []const u8, const full: []const u8 = if (builtin or !f.hasPath())
            .{ f.base, f.base }
        else if (platforms)
            .{ f.base, try std.fmt.allocPrint(a, "platform {s}", .{f.base}) }
        else if (package != null) blk: {
            const named = try std.fmt.allocPrint(a, "package {s} {s}", .{ mark, f.base });
            // The platform's own package, as its own modules.
            break :blk .{ if (std.mem.eql(u8, hash, platform_package)) f.base else named, named };
        } else if (compilers) |rest| blk: {
            const named = try std.fmt.allocPrint(a, "Roc's {s} platform {s}", .{ rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse 0], f.base });
            break :blk .{ named, named };
        } else if (lost != null) blk: {
            const named = try std.fmt.allocPrint(a, "{s} in unnamed folder {s}", .{ f.base, mark });
            break :blk .{ named, named };
        } else .{ short, try std.fmt.allocPrint(a, "app {s}", .{short}) };
        f.label = if (labels.contains(plain)) full else plain;
        // Two package folders may begin alike.
        if (labels.contains(f.label) and hash.len > mark.len) f.label = try std.fmt.allocPrint(a, "{s} of {s}", .{ f.base, hash });
        try labels.put(a, f.label, {});
        f.origin = if (!f.hasPath() or builtin or lost != null)
            null
        else if (platforms or compilers != null or (package != null and std.mem.eql(u8, hash, platform_package)))
            .platform
        else if (platform == null or (platform.?.len == 0 and folderOf(f.path).len == 0))
            null
        else
            .app;
    };
}

/// The label of the only file of this module name; "" when there are more,
/// and the name itself when the build has none.
pub fn labelOf(files: *const Files, base: []const u8) []const u8 {
    var only: ?[]const u8 = null;
    for (files.values()) |f| if (std.mem.eql(u8, f.base, base)) {
        if (only != null) return "";
        only = f.label;
    };
    return only orelse base;
}

fn testPlace(a: Allocator, paths: []const []const u8, platform_main: ?[]const u8) !Files {
    var files: Files = .empty;
    for (paths) |path| try files.put(a, path, .init(path, null));
    try place(a, &files, platform_main, "GYFo1gp8RhQ5");
    return files;
}

fn expectFile(files: *const Files, path: []const u8, label: []const u8, origin: ?origins.Origin) !void {
    try std.testing.expectEqualStrings(label, files.get(path).?.label);
    try std.testing.expectEqual(origin, files.get(path).?.origin);
}

test "a file is called what a person would call it, and no two alike" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The platform's files come first here, and give way all the same.
    const files = try testPlace(a, &.{
        "platform/main.roc",                      "platform/Term.roc",                    "platform/Fuzz.roc",
        "main.roc",                               "Term.roc",                             "Views/Home.roc",
        "../util/Text.roc",                       "Builtin.roc",                          "<roc-builtin>/Builtin.roc",
        "<roc-packages>/GYFo1gp8RhQ5/Solver.roc", "<roc-packages>/GYFo1gp8RhQ5/Term.roc", "<roc-packages>/4ztaWv7DAAAA/Json.roc",
        "<roc-packages>/4ztaWv7DBBBB/Json.roc",   "<roc-platform>/default/main.roc",      "<roc-module>/0303030303030303/main.roc",
        "<roc-module>/0404040404040404/main.roc", "<roc-generated>",
    }, "platform/main.roc");
    try expectFile(&files, "main.roc", "main", .app);
    try expectFile(&files, "platform/main.roc", "platform main", .platform);
    try expectFile(&files, "Term.roc", "Term", .app);
    try expectFile(&files, "platform/Term.roc", "platform Term", .platform);
    try expectFile(&files, "platform/Fuzz.roc", "Fuzz", .platform);
    try expectFile(&files, "Views/Home.roc", "Views/Home", .app);
    try expectFile(&files, "../util/Text.roc", "../util/Text", .app);
    try expectFile(&files, "<roc-builtin>/Builtin.roc", "Builtin", null);
    try expectFile(&files, "Builtin.roc", "app Builtin", .app);
    try expectFile(&files, "<roc-packages>/GYFo1gp8RhQ5/Solver.roc", "Solver", .platform);
    try expectFile(&files, "<roc-packages>/GYFo1gp8RhQ5/Term.roc", "package GYFo1gp8 Term", .platform);
    try expectFile(&files, "<roc-packages>/4ztaWv7DAAAA/Json.roc", "package 4ztaWv7D Json", .app);
    try expectFile(&files, "<roc-packages>/4ztaWv7DBBBB/Json.roc", "Json of 4ztaWv7DBBBB", .app);
    try expectFile(&files, "<roc-platform>/default/main.roc", "Roc's default platform main", .platform);
    try expectFile(&files, "<roc-module>/0303030303030303/main.roc", "main in unnamed folder 03030303", null);
    try expectFile(&files, "<roc-module>/0404040404040404/main.roc", "main in unnamed folder 04040404", null);
    try expectFile(&files, "<roc-generated>", "<roc-generated>", null);
    try std.testing.expectEqualStrings("Fuzz", labelOf(&files, "Fuzz"));
    try std.testing.expectEqualStrings("", labelOf(&files, "Term"));
    try std.testing.expectEqualStrings("Gone", labelOf(&files, "Gone"));
}

test "where the path does not tell, nothing is said" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Module names of an older compiler.
    const old = try testPlace(a, &.{ "main", "Term", "Builtin" }, null);
    for ([_][]const u8{ "main", "Term", "Builtin" }) |name| try expectFile(&old, name, name, null);
    // A platform beside the application's root file.
    const beside = try testPlace(a, &.{ "main.roc", "Term.roc", "../util/Text.roc" }, "main.roc");
    try expectFile(&beside, "Term.roc", "Term", null);
    try expectFile(&beside, "../util/Text.roc", "../util/Text", .app);
    // A platform that is not found.
    const unknown = try testPlace(a, &.{ "main.roc", "<roc-packages>/GYFo1gp8RhQ5/Solver.roc" }, null);
    try expectFile(&unknown, "main.roc", "main", null);
    try expectFile(&unknown, "<roc-packages>/GYFo1gp8RhQ5/Solver.roc", "Solver", .platform);
    // A downloaded platform.
    const released = try testPlace(a, &.{ "main.roc", "<roc-packages>/77777777aaaa/main.roc", "<roc-packages>/77777777aaaa/Term.roc" }, "<roc-packages>/77777777aaaa/main.roc");
    try expectFile(&released, "main.roc", "main", .app);
    try expectFile(&released, "<roc-packages>/77777777aaaa/main.roc", "platform main", .platform);
    try expectFile(&released, "<roc-packages>/77777777aaaa/Term.roc", "Term", .platform);
}

test "paths join and end as on disk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][3][]const u8{
        .{ ".", "<roc-builtin>/Builtin.roc", "<roc-builtin>/Builtin.roc" },
        .{ "", "main", "main" },
        .{ "platform", "main.roc", "platform/main.roc" },
        .{ "./../util", "Text.roc", "../util/Text.roc" },
        .{ ".", "./Fuzz", "Fuzz" },
    }) |row| try std.testing.expectEqualStrings(row[2], try join(a, row[0], row[1]));
    for ([_][2][]const u8{
        .{ "../../util/Text.roc", "util/Text.roc" },
        .{ "<roc-packages>/4zta/Json.roc", "4zta/Json.roc" },
        .{ "<roc-module>/0303/main.roc", "main.roc" },
    }) |row| {
        const file: File = .init(row[0], null);
        try std.testing.expectEqualStrings(row[1], file.onDisk());
    }
}

test "a checksum is of the source with LF line endings" {
    try std.testing.expectEqual(digestOf("a\nb\n"), digestOf("a\r\nb\r\n"));
    try std.testing.expect(!std.mem.eql(u8, &digestOf("a\rb"), &digestOf("a\nb")));
    try std.testing.expectEqualStrings("900150983cd24fb0d6963f7d28e17f72", &std.fmt.bytesToHex(digestOf("abc"), .lower));
}
