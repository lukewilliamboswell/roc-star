//! Whether a function in the debug info is the application's or the
//! platform's.
//!
//! Roc's debug info names a source file by its module alone: no package and
//! no path. An application's `Engine.roc` and the platform's `Engine.roc`
//! are one file entry, so a module name does not say whose code a function
//! is. A function's name and its lines do: `platform_declarations.txt` lists
//! every function the platform and its package declare, with the lines each
//! covers, and a function is the platform's when it lies on them.
const std = @import("std");
const Allocator = std.mem.Allocator;

const listing = @embedFile("platform_declarations.txt");

pub const Span = struct { first: u32, last: u32 };
const Declarations = std.StringHashMapUnmanaged([]const Span);
const Table = std.StringHashMapUnmanaged(Declarations);

/// Lines of the list: `#` comments, `package URL`, and one line per module,
/// `Module name:first-last,first-last name:first-last ...`.
fn parse(a: Allocator, text: []const u8) !Table {
    var table: Table = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        if (line[0] == '#' or std.mem.startsWith(u8, line, "package ")) continue;
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const module = try table.getOrPut(a, words.next() orelse continue);
        if (!module.found_existing) module.value_ptr.* = .empty;
        while (words.next()) |word| {
            const colon = std.mem.indexOfScalar(u8, word, ':') orelse return error.BadDeclaration;
            var spans: std.ArrayList(Span) = .empty;
            var ranges = std.mem.splitScalar(u8, word[colon + 1 ..], ',');
            while (ranges.next()) |range| {
                const dash = std.mem.indexOfScalar(u8, range, '-') orelse return error.BadDeclaration;
                try spans.append(a, .{ .first = try std.fmt.parseInt(u32, range[0..dash], 10), .last = try std.fmt.parseInt(u32, range[dash + 1 ..], 10) });
            }
            // A module of the platform and one of its package may share a name.
            const known = try module.value_ptr.getOrPut(a, word[0..colon]);
            if (known.found_existing) try spans.appendSlice(a, known.value_ptr.*);
            known.value_ptr.* = spans.items;
        }
    }
    return table;
}

fn covers(spans: []const Span, line: u32) bool {
    for (spans) |s| if (line >= s.first and line <= s.last) return true;
    return false;
}

pub const Origin = enum { app, platform };

pub const Function = struct {
    /// As shown: `Engine.compile`, `take_node`, or `Engine:12#1` for a closure.
    name: []const u8,
    /// Where the debug info says it is declared; "" when it does not say.
    module: []const u8,
    /// Its declaration or the first line of its body; 0 when unknown.
    line: u32,
    /// The function this one is inlined into, where it is inlined at all.
    parent: ?u32 = null,
};
pub const Row = struct { function: u32, line: u32 };

/// What one build has under one of the platform's module names.
const Module = struct {
    declarations: *const Declarations,
    app: u32 = 0,
    platform: u32 = 0,
    /// Lines the application's functions of this module are known to cover.
    app_lines: ?Span = null,
    closures_on: u32 = 0,
    closures_off: u32 = 0,

    fn only(self: *const Module) ?Origin {
        if (self.app > 0 and self.platform > 0) return null;
        if (self.app > 0) return .app;
        if (self.platform > 0) return .platform;
        // Nothing but closures is left of the module.
        return if (self.closures_on > 0 and self.closures_off == 0) .platform else .app;
    }

    fn coversLine(self: *const Module, line: u32) bool {
        var it = self.declarations.valueIterator();
        while (it.next()) |spans| if (covers(spans.*, line)) return true;
        return false;
    }

    /// A line on its own, in a module both sides have: the platform's only
    /// where the application is not known to have code.
    fn ofLine(self: *const Module, line: u32) Origin {
        if (self.app_lines) |own| if (line >= own.first and line <= own.last) return .app;
        return if (line != 0 and self.coversLine(line)) .platform else .app;
    }
};

pub const Origins = struct {
    modules: std.StringHashMapUnmanaged(Module) = .empty,
    /// By function index; null for functions of other modules.
    functions: []const ?Origin = &.{},

    /// The origin of code of `module` at `line` whose function is declared
    /// elsewhere (a builtin inlined there). `around` is the origin of the
    /// function of that module it is inlined into, when there is one.
    pub fn ofCode(self: *const Origins, module: []const u8, line: u32, around: ?Origin) Origin {
        const m = self.modules.getPtr(module) orelse return .app;
        return m.only() orelse around orelse m.ofLine(line);
    }

    pub fn ofFunction(self: *const Origins, index: u32) Origin {
        return if (index < self.functions.len) self.functions[index] orelse .app else .app;
    }
};

/// Methods the compiler writes; no source declares them.
const derived = [_][]const u8{ "is_eq", "to_hash", "to_inspect", "encoder_for", "parser_for" };

/// `Engine:12#1`, or `boxy.lambda` from the development backend.
fn isClosure(name: []const u8) bool {
    return std.mem.indexOfScalar(u8, name, '#') != null or std.mem.startsWith(u8, name, "boxy.");
}

/// The platform's `main.roc` provides these to the host, and no app can.
fn isEntryPoint(module: []const u8, bare: []const u8) bool {
    if (!std.mem.eql(u8, module, "main")) return false;
    const pure = std.mem.trimEnd(u8, bare, "!");
    return std.mem.startsWith(u8, bare, "roc_star_") or std.mem.endsWith(u8, pure, "_for_host");
}

const Lines = struct { on: u32 = 0, off: u32 = 0, first: u32 = 0, last: u32 = 0 };

/// Whose a named function is, or null when the evidence is too thin. A
/// declaration line is exact. Rows are not: a function inlined in several
/// places carries lines of its callers, sometimes more of them than its own.
fn judge(declarations: *const Declarations, f: Function, bare: []const u8, rows: Lines) ?Origin {
    if (isEntryPoint(f.module, bare)) return .platform;
    const spans = declarations.get(bare) orelse {
        for (derived) |d| if (std.mem.eql(u8, bare, d)) return null;
        return .app;
    };
    if (f.line != 0) return if (covers(spans, f.line)) .platform else .app;
    if (rows.on > 0 and rows.on * 4 >= rows.off) return .platform;
    // One line alone may be a caller.
    return if (rows.first != rows.last) .app else null;
}

pub fn find(a: Allocator, functions: []const Function, rows: []const Row) !Origins {
    const table = try a.create(Table);
    table.* = try parse(a, listing);
    var self: Origins = .{};
    const origins = try a.alloc(?Origin, functions.len);
    @memset(origins, null);
    const lines = try a.alloc(Lines, functions.len);
    @memset(lines, .{});
    for (rows) |row| {
        const f = functions[row.function];
        if (row.line == 0) continue;
        const declarations = table.getPtr(f.module) orelse continue;
        const l = &lines[row.function];
        const spans = declarations.get(bareName(f.name)) orelse &.{};
        if (covers(spans, row.line)) l.on += 1 else l.off += 1;
        l.first = if (l.first == 0) row.line else @min(l.first, row.line);
        l.last = @max(l.last, row.line);
    }
    for (functions, lines, origins) |f, l, *origin| {
        const declarations = table.getPtr(f.module) orelse continue;
        const module = try self.modules.getOrPut(a, f.module);
        if (!module.found_existing) module.value_ptr.* = .{ .declarations = declarations };
        const m = module.value_ptr;
        if (isClosure(f.name)) {
            const line = if (f.line != 0) f.line else l.first;
            if (line == 0) continue;
            if (m.coversLine(line)) m.closures_on += 1 else m.closures_off += 1;
            continue;
        }
        origin.* = judge(declarations, f, bareName(f.name), l);
        switch (origin.* orelse continue) {
            .platform => m.platform += 1,
            .app => {
                m.app += 1;
                const first = if (f.line != 0) f.line else l.first;
                if (first == 0) continue;
                // Only the declaration is exact; rows may stray.
                const last = if (f.line == 0 or l.last < f.line) first else l.last;
                m.app_lines = if (m.app_lines) |own| .{ .first = @min(own.first, first), .last = @max(own.last, last) } else .{ .first = first, .last = last };
            },
        }
    }
    // Closures, and functions with too little evidence of their own.
    for (functions, lines, origins, 0..) |f, l, *origin, index| {
        if (origin.* != null) continue;
        const m = self.modules.getPtr(f.module) orelse continue;
        origin.* = m.only() orelse enclosing(functions, origins, @intCast(index)) orelse m.ofLine(if (f.line != 0) f.line else l.first);
    }
    self.functions = origins;
    return self;
}

/// The origin of the innermost function of the same module that function
/// `index` is inlined into.
fn enclosing(functions: []const Function, origins: []const ?Origin, index: u32) ?Origin {
    var at = functions[index].parent;
    var hops: usize = 0;
    while (at) |parent| : (hops += 1) {
        if (hops == 64) return null;
        if (std.mem.eql(u8, functions[parent].module, functions[index].module)) if (origins[parent]) |origin| return origin;
        at = functions[parent].parent;
    }
    return null;
}

pub fn bareName(name: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| name[dot + 1 ..] else name;
}

// ------------------------------------------------------------ the list

fn indentation(line: []const u8) usize {
    return line.len - std.mem.trimStart(u8, line, " \t").len;
}

/// `name = |...|`, `name = value` at the top of a module or of its type, or
/// `name =` with the value on the next line.
fn declaredName(line: []const u8, outer: usize) ?[]const u8 {
    const text = std.mem.trimStart(u8, line, " \t");
    var end: usize = 0;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) end += 1;
    if (end == 0 or !(std.ascii.isLower(text[0]) or text[0] == '_')) return null;
    if (end < text.len and text[end] == '!') end += 1;
    const rest = text[end..];
    if (!std.mem.startsWith(u8, rest, " =") or (rest.len > 2 and rest[2] != ' ')) return null;
    const value = std.mem.trim(u8, rest[2..], " ");
    if (value.len > 0 and value[0] != '|' and indentation(line) > outer) return null;
    return text[0..end];
}

fn hasDefault(line: []const u8) bool {
    const text = std.mem.trimStart(u8, line, " \t");
    const colon = std.mem.indexOf(u8, text, " : ") orelse return false;
    const value = std.mem.indexOf(u8, text, " ?? ") orelse return false;
    return colon < value and std.mem.indexOfAny(u8, text[0..colon], " (") == null and text[0] != '#';
}

pub const Declared = std.StringArrayHashMapUnmanaged(std.ArrayList(Span));

/// The functions `source` declares, by name without the type, with the lines
/// each covers.
pub fn declaredIn(a: Allocator, source: []const u8) !Declared {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, source, '\n');
    var outer: usize = std.math.maxInt(usize);
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        try lines.append(a, line);
        if (line.len > 0 and indentation(line) > 0) outer = @min(outer, indentation(line));
    }
    var names: Declared = .empty;
    for (lines.items, 0..) |line, start| {
        if (hasDefault(line)) {
            // The value of `field : Type ?? value` is a function of its own.
            const entry = try names.getOrPut(a, "??");
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            const spans = entry.value_ptr.items;
            if (spans.len > 0 and spans[spans.len - 1].last == start) spans[spans.len - 1].last += 1 else try entry.value_ptr.append(a, .{ .first = @intCast(start + 1), .last = @intCast(start + 1) });
            continue;
        }
        const name = declaredName(line, outer) orelse continue;
        const depth = indentation(line);
        var last = start;
        for (lines.items[start + 1 ..], start + 1..) |next, at| {
            if (next.len == 0) continue;
            if (indentation(next) <= depth) {
                // `|args|` and `}, {` continue the declaration; `}` ends it.
                const text = std.mem.trimStart(u8, next, " \t");
                if (indentation(next) < depth or std.mem.indexOfScalar(u8, "})]|", text[0]) == null) break;
                last = at;
                if (text[0] != '|' and std.mem.indexOfScalar(u8, "{([|", text[text.len - 1]) == null) break;
                continue;
            }
            last = at;
        }
        const entry = try names.getOrPut(a, name);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(a, .{ .first = @intCast(start + 1), .last = @intCast(last + 1) });
    }
    return names;
}

/// Whether a function shown as `name` is declared in `declared` over `line`.
pub fn declares(declared: *const Declared, name: []const u8, line: u32) bool {
    const spans = declared.get(bareName(name)) orelse return false;
    return covers(spans.items, line);
}

/// Whether source text declares a function of this name at all: closures and
/// the methods the compiler writes are declared nowhere.
pub fn isDeclarable(name: []const u8) bool {
    if (name.len == 0 or std.mem.indexOfAny(u8, name, ":#~<> ") != null or isClosure(name)) return false;
    for (derived) |d| if (std.mem.eql(u8, bareName(name), d)) return false;
    return true;
}

fn listModule(a: Allocator, out: *std.ArrayList(u8), module: []const u8, source: []const u8) !void {
    const names = try declaredIn(a, source);
    if (names.count() == 0) return;
    try out.appendSlice(a, module);
    for (names.keys(), names.values()) |name, spans| {
        try out.print(a, " {s}:", .{name});
        for (spans.items, 0..) |s, i| try out.print(a, "{s}{d}-{d}", .{ if (i == 0) "" else ",", s.first, s.last });
    }
    try out.append(a, '\n');
}

fn listDirectory(a: Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".roc")) try names.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    for (names.items) |name| try listModule(a, out, name[0 .. name.len - 4], try dir.readFileAlloc(io, name, a, .limited(1 << 22)));
}

const heading =
    \\# The functions of the platform and of the package it uses, with the lines
    \\# each covers; `??` stands for the default values of record fields. Written
    \\# by the test in src/perf/origins.zig: run it with
    \\# ROC_STAR_UPDATE_DECLARATIONS=1 after changing a file in platform/.
    \\
;

test "platform_declarations.txt lists the platform's sources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const main = std.Io.Dir.cwd().readFileAlloc(io, "platform/main.roc", a, .limited(1 << 20)) catch return error.SkipZigTest;
    const at = std.mem.indexOf(u8, main, "packages { sat: \"") orelse return error.PlatformPackagesChanged;
    const url = std.mem.sliceTo(main[at + "packages { sat: \"".len ..], '"');
    var listed: std.ArrayList(u8) = .empty;
    try listed.appendSlice(a, heading);
    try listDirectory(a, &listed, "platform");
    const own = listed.items.len;
    try listed.print(a, "package {s}\n", .{url});
    const with_url = listed.items.len;

    const package = std.mem.sliceTo(std.fs.path.basename(url), '.');
    const have_package = blk: {
        for ([_]struct { [:0]const u8, []const u8 }{
            .{ "ROC_CACHE_DIR", "" },   .{ "XDG_CACHE_HOME", "/roc" }, .{ "LOCALAPPDATA", "/roc" },
            .{ "HOME", "/.cache/roc" },
        }) |place| {
            const root = std.c.getenv(place[0]) orelse continue;
            const path = try std.fmt.allocPrint(a, "{s}{s}/packages/{s}", .{ std.mem.span(root), place[1], package });
            listDirectory(a, &listed, path) catch continue;
            break :blk true;
        }
        break :blk false;
    };
    if (std.c.getenv("ROC_STAR_UPDATE_DECLARATIONS") != null) {
        if (!have_package) return error.PlatformPackageNotInRocCache;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "src/perf/platform_declarations.txt", .data = listed.items });
        return;
    }
    const text = try std.mem.replaceOwned(u8, a, listing, "\r\n", "\n");
    const current = std.mem.startsWith(u8, text, listed.items[0..with_url]) and (!have_package or std.mem.eql(u8, text, listed.items));
    if (!current) {
        std.debug.print("platform/ or its package changed ({s}): run this test with ROC_STAR_UPDATE_DECLARATIONS=1 and commit src/perf/platform_declarations.txt\n", .{if (std.mem.startsWith(u8, text, listed.items[0..own])) "package" else "platform/"});
        return error.StalePlatformDeclarations;
    }
}

test "declarations cover their bodies and no more" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try listModule(a, &out, "Engine",
        \\Engine := [].{
        \\  Options := { depth : U64, name : Str }
        \\  run! : U64 => U64
        \\  run! = |n| {
        \\    limit = 5
        \\    twice = |x| x * 2
        \\    twice(n + limit)
        \\  }
        \\  size = |{ a }| a
        \\}
        \\
        \\prepare = |a,
        \\  b|
        \\  a + b
        \\
        \\pick = |x| match x {
        \\  1 => 2
        \\  _ => 3
        \\}
        \\Limits := {
        \\  steps : U64 ?? 5,
        \\  states : U64 ?? 9,
        \\}
    );
    try std.testing.expectEqualStrings("Engine run!:4-8 twice:6-6 size:9-9 prepare:12-14 pick:16-19 ??:21-22\n", out.items);
}

test "a module both sides have is split by declaration, never by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const table = try parse(a, listing);
    const compile = table.get("Engine").?.get("compile").?[0].first;
    // The platform's own, wherever it is alone.
    {
        const o = try find(a, &.{
            .{ .name = "Engine.compile", .module = "Engine", .line = compile },
            .{ .name = "Engine:424#1", .module = "Engine", .line = 424 },
            .{ .name = "Core.solve_step", .module = "main", .line = 3 },
            .{ .name = "Engine.Report.is_eq", .module = "Engine", .line = 0 },
        }, &.{});
        for (0..2) |i| try std.testing.expectEqual(Origin.platform, o.ofFunction(@intCast(i)));
        try std.testing.expectEqual(Origin.platform, o.ofFunction(3));
        try std.testing.expectEqual(Origin.platform, o.ofCode("Engine", 9, null));
    }
    // The application's own module, even with a function the platform's has.
    {
        const o = try find(a, &.{
            .{ .name = "Engine.gears", .module = "Engine", .line = 3 },
            .{ .name = "Engine.compile", .module = "Engine", .line = compile + 200 },
            .{ .name = "Engine:9#1", .module = "Engine", .line = 9 },
            .{ .name = "Gauge.read", .module = "Gauge", .line = 9 },
        }, &.{});
        for (0..4) |i| try std.testing.expectEqual(Origin.app, o.ofFunction(@intCast(i)));
        try std.testing.expectEqual(Origin.app, o.ofCode("Engine", 424, null));
    }
    // Both in one build.
    {
        const o = try find(a, &.{
            .{ .name = "Engine.gears", .module = "Engine", .line = 0 },
            .{ .name = "Engine.compile", .module = "Engine", .line = compile },
            .{ .name = "Engine:424#1", .module = "Engine", .line = 424 },
            .{ .name = "Engine:8#1", .module = "Engine", .line = 8, .parent = 0 },
            .{ .name = "main:103#1", .module = "main", .line = 103, .parent = 5 },
            .{ .name = "roc_star_goals", .module = "main", .line = 103 },
            .{ .name = "main:100#1", .module = "main", .line = 100 },
            .{ .name = "cases", .module = "main", .line = 90, .parent = null },
            .{ .name = "target", .module = "main", .line = 140, .parent = null },
        }, &.{ .{ .function = 0, .line = 4 }, .{ .function = 0, .line = 9 } });
        for ([_]Origin{ .app, .platform, .platform, .app, .platform, .platform, .app, .app, .app }, 0..) |expected, i| {
            try std.testing.expectEqual(expected, o.ofFunction(@intCast(i)));
        }
        // A builtin inlined in either is the side's it is inlined into.
        try std.testing.expectEqual(Origin.platform, o.ofCode("Engine", 6, .platform));
        try std.testing.expectEqual(Origin.app, o.ofCode("Engine", 6, null));
    }
}
