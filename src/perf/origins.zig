//! Whether a function in the debug info is the application's or the
//! platform's.
//!
//! A build whose debug info gives each source file its path says so itself (see
//! `source_files.zig`), and nothing here is asked. An older compiler names a
//! file by its module alone: no package and no path. An application's `Engine.roc` and the platform's `Engine.roc`
//! are one file entry, so a module name does not say whose code a function
//! is. A function's name and its lines do: `platform_declarations.txt` lists
//! every function the platform and its package declare, with the lines each
//! covers, and a function is the platform's when it lies on them.
//!
//! A closure has no name. A line that no declaration of the platform covers
//! is not the platform's. One that a declaration covers may be either's: then
//! only the function it is directly inlined into can tell, and where that
//! cannot either, the origin is unknown. It is never guessed.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const listing = @embedFile("platform_declarations.txt");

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

pub const Origin = enum { app, platform, unknown };

pub const Function = struct {
    /// As shown: `Engine.compile`, `take_node`, or `Engine:12#1` for a closure.
    name: []const u8,
    /// Where the debug info says it is declared; "" when it does not say.
    module: []const u8,
    /// Its declaration or the first line of its body; 0 when unknown.
    line: u32,
    /// The function this one is inlined into, where it is inlined at all.
    parent: ?u32 = null,
    /// Whose it is, when the path of its file says so.
    known: ?Origin = null,
};
/// A line of the function's own code, or of a call in it, in its own module.
pub const Row = struct { function: u32, line: u32 };

/// What one build has under one of the platform's module names.
const Module = struct {
    name: []const u8,
    declarations: *const Declarations,
    app: u32 = 0,
    platform: u32 = 0,

    /// Whose the module is, when the build has code of one side alone. Every
    /// program has a `main` of both.
    fn only(self: *const Module) ?Origin {
        if (std.mem.eql(u8, self.name, "main") or (self.app > 0) == (self.platform > 0)) return null;
        return if (self.app > 0) .app else .platform;
    }

    fn coversLine(self: *const Module, line: u32) bool {
        var it = self.declarations.valueIterator();
        while (it.next()) |spans| if (covers(spans.*, line)) return true;
        return false;
    }
};

pub const Origins = struct {
    modules: std.StringHashMapUnmanaged(Module) = .empty,
    /// All that the platform declares, by module.
    table: Table = .empty,
    /// By function index; null for functions of other modules.
    functions: []const ?Origin = &.{},

    /// The origin of code of `module` at `line`. `around` is the origin of
    /// the function of that module it is in, or of the one its builtins are
    /// inlined into.
    pub fn ofCode(self: *const Origins, module: []const u8, line: u32, around: ?Origin) Origin {
        const m = self.modules.getPtr(module) orelse return .app;
        if (line != 0 and !m.coversLine(line)) return .app;
        return m.only() orelse around orelse .unknown;
    }

    /// The origin of a function whose file the compiler did not record, by its
    /// name and a line of its code in `module`; null when they do not tell.
    pub fn ofName(self: *const Origins, module: []const u8, name: []const u8, line: u32) ?Origin {
        const m = self.modules.getPtr(module) orelse return null;
        const bare = bareName(name);
        if (isEntryPoint(module, bare)) return .platform;
        if (!isDeclarable(name) or std.mem.startsWith(u8, name, "roc__")) return null;
        if (m.declarations.get(bare)) |spans| return if (covers(spans, line)) .platform else null;
        // A function of another module of the platform, with code inlined in it.
        var others = self.table.valueIterator();
        while (others.next()) |declarations| if (declarations.contains(bare)) return null;
        return .app;
    }

    /// Whether a function is one of the compiler's builtins, which have the
    /// lines of their callers where no record of their own says otherwise.
    pub fn isBuiltin(module: []const u8, name: []const u8) bool {
        return std.mem.eql(u8, module, "Builtin") or (module.len == 0 and (std.mem.startsWith(u8, name, "list_") or std.mem.startsWith(u8, name, "dict_") or std.mem.startsWith(u8, name, "str_") or std.mem.startsWith(u8, name, "box_")));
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

/// The host's names for the functions the platform's `main.roc` provides.
fn isEntryPoint(module: []const u8, bare: []const u8) bool {
    return std.mem.eql(u8, module, "main") and std.mem.startsWith(u8, bare, "roc_star_");
}

/// How many rows of a function lie on the platform's declaration of its name,
/// on others of the platform's, and on none.
const Lines = struct { on: u32 = 0, others: u32 = 0, outside: u32 = 0 };

/// Whose a function is by its own name and lines, or null when they do not
/// tell. Its rows are its callers' too where it is inlined, but all of them
/// are lines of one file.
fn judge(m: *const Module, f: Function, bare: []const u8, rows: Lines) ?Origin {
    if (isEntryPoint(f.module, bare)) return .platform;
    const spans = if (isClosure(f.name)) null else m.declarations.get(bare);
    if (f.line != 0) {
        if (spans) |own| return if (covers(own, f.line)) .platform else .app;
        if (!m.coversLine(f.line)) return .app;
    } else {
        if (rows.outside > 0) return .app;
        if (spans != null and rows.on > 0) return .platform;
    }
    return if (spans == null and !isClosure(f.name) and !isDerived(bare)) .app else null;
}

fn isDerived(bare: []const u8) bool {
    for (derived) |d| if (std.mem.eql(u8, bare, d)) return true;
    return false;
}

fn find(a: Allocator, functions: []const Function, rows: []const Row) !Origins {
    return findIn(a, listing, functions, rows);
}

/// `text` is a list like `platform_declarations.txt`.
pub fn findIn(a: Allocator, text: []const u8, functions: []const Function, rows: []const Row) !Origins {
    const table = try a.create(Table);
    table.* = try parse(a, text);
    var self: Origins = .{ .table = table.* };
    const origins = try a.alloc(?Origin, functions.len);
    for (functions, origins) |f, *origin| origin.* = f.known;
    for (functions) |f| {
        if (f.known != null) continue;
        const declarations = table.getPtr(f.module) orelse continue;
        const module = try self.modules.getOrPut(a, f.module);
        if (!module.found_existing) module.value_ptr.* = .{ .name = f.module, .declarations = declarations };
    }
    const lines = try a.alloc(Lines, functions.len);
    @memset(lines, .{});
    for (rows) |row| {
        const f = functions[row.function];
        if (row.line == 0 or f.known != null) continue;
        const m = self.modules.getPtr(f.module) orelse continue;
        const l = &lines[row.function];
        const spans = m.declarations.get(bareName(f.name)) orelse &.{};
        if (covers(spans, row.line)) l.on += 1 else if (m.coversLine(row.line)) l.others += 1 else l.outside += 1;
    }
    for (functions, lines, origins) |f, l, *origin| {
        if (f.known != null) continue;
        const m = self.modules.getPtr(f.module) orelse continue;
        origin.* = judge(m, f, bareName(f.name), l);
        switch (origin.* orelse continue) {
            .platform => m.platform += 1,
            .app => m.app += 1,
            .unknown => unreachable,
        }
    }
    const judged = try a.dupe(?Origin, origins);
    for (functions, origins, 0..) |f, *origin, index| {
        if (origin.* != null) continue;
        const m = self.modules.getPtr(f.module) orelse continue;
        origin.* = m.only() orelse enclosing(functions, judged, @intCast(index)) orelse .unknown;
    }
    self.functions = origins;
    return self;
}

/// The origin of the innermost judged function that function `index` is
/// inlined into, when every function up to it is of the same module. Code of
/// another module in between calls whatever it was given, and so may a
/// function of the platform, except those of its `main`.
///
/// The platform's `main` makes no closure, as a test here checks, so one that
/// code of another module calls is the application's.
fn enclosing(functions: []const Function, judged: []const ?Origin, index: u32) ?Origin {
    var at = functions[index].parent;
    var hops: usize = 0;
    while (at) |parent| : (hops += 1) {
        const module = functions[parent].module;
        if (hops == 64) return null;
        if (!std.mem.eql(u8, module, functions[index].module)) {
            const known = module.len > 0 and module[0] != '<';
            return if (known and isClosure(functions[index].name) and std.mem.eql(u8, functions[index].module, "main")) .app else null;
        }
        if (judged[parent]) |origin| return if (origin == .app or std.mem.eql(u8, functions[parent].module, "main")) origin else null;
        at = functions[parent].parent;
    }
    return null;
}

/// Whether the platform's `main.roc` declares `name` over `line`, or it is the
/// host's name for one of those functions.
pub const PlatformMain = struct {
    module: Module,

    pub fn init(a: Allocator, text: []const u8) !PlatformMain {
        const table = try a.create(Table);
        table.* = try parse(a, text);
        return .{ .module = .{ .name = "main", .declarations = table.getPtr("main") orelse return error.BadDeclaration } };
    }

    pub fn has(self: *const PlatformMain, name: []const u8, line: u32) bool {
        const bare = bareName(name);
        if (isEntryPoint("main", bare)) return self.module.coversLine(line);
        return covers(self.module.declarations.get(bare) orelse return false, line);
    }
};

/// The package-cache folder of the package the platform uses.
pub fn platformPackage(text: []const u8) []const u8 {
    const start = "\npackage ";
    const at = (std.mem.indexOf(u8, text, start) orelse return "") + start.len;
    const url = text[at .. std.mem.indexOfAnyPos(u8, text, at, "\r\n") orelse text.len];
    return std.mem.sliceTo(std.fs.path.basenamePosix(url), '.');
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
    return !isDerived(bareName(name));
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

pub fn listDirectory(a: Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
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
        try std.testing.expectEqual(Origin.platform, o.ofCode("Engine", compile, null));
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
        // Two closures on lines of the platform's, inlined into nothing.
        for ([_]Origin{ .app, .platform, .unknown, .app, .platform, .platform, .unknown, .app, .app }, 0..) |expected, i| {
            try std.testing.expectEqual(expected, o.ofFunction(@intCast(i)));
        }
        // A builtin inlined in either is the side's it is inlined into.
        try std.testing.expectEqual(Origin.platform, o.ofCode("Engine", compile, .platform));
        try std.testing.expectEqual(Origin.app, o.ofCode("Engine", 6, .app));

        try std.testing.expectEqual(Origin.unknown, o.ofCode("Engine", compile, null));
    }
}

test "the platform's main.roc makes no closure" {
    const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "platform/main.roc", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(source);
    var lines = std.mem.tokenizeAny(u8, source, "\r\n");
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        const bar = std.mem.indexOfScalar(u8, line, '|') orelse continue;
        // `name = |arguments| body`, or `name = || body`.
        try std.testing.expect(std.mem.endsWith(u8, line[0..bar], " = ") and std.ascii.isLower(line[0]));
        const end = std.mem.indexOfScalarPos(u8, line, bar + 1, '|').?;
        try std.testing.expect(std.mem.indexOfScalar(u8, line[end + 1 ..], '|') == null);
    }
}

test "a line that two main.roc files have never decides whose code it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const table = try parse(a, listing);
    const run_line = table.get("main").?.get("run_for_host!").?[0].first;
    const plan_line = table.get("main").?.get("plan_for_host").?[0].first;
    // Between two declarations there is a line of neither.
    try std.testing.expect(!covers(table.get("main").?.get("run_for_host!").?, run_line + 1));
    const functions = [_]Function{
        // The host's call of the platform, and what the compiler puts in it.
        .{ .name = "roc_star_run", .module = "main", .line = 0 },
        .{ .name = "main:9#1", .module = "main", .line = run_line, .parent = 0 },
        .{ .name = "run_for_host!", .module = "main", .line = run_line, .parent = 1 },
        // The app's closure, given to the platform, on the platform's lines:
        // one line, a line and the next, and with a line of its own.
        .{ .name = "Fuzz:301#3", .module = "Fuzz", .line = 301, .parent = 2 },
        .{ .name = "main:133#1", .module = "main", .line = 0, .parent = 3 },
        .{ .name = "main:133#2", .module = "main", .line = 0, .parent = 3 },
        .{ .name = "main:133#3", .module = "main", .line = plan_line, .parent = 3 },
        .{ .name = "main:133#4", .module = "main", .line = run_line + 1, .parent = 3 },
        // Called from the app's function.
        .{ .name = "on_bytes", .module = "main", .line = 84 },
        .{ .name = "main:133#5", .module = "main", .line = plan_line, .parent = 8 },
        // Compiled on its own: nothing says who calls it.
        .{ .name = "main:133#6", .module = "main", .line = plan_line },
        .{ .name = "main:133#7", .module = "main", .line = 0, .parent = 12 },
        .{ .name = "decode_input_with", .module = "", .line = 0 },
        .{ .name = "Fuzz.target_with!", .module = "Fuzz", .line = table.get("Fuzz").?.get("target_with!").?[0].first },
    };
    const o = try find(a, &functions, &.{
        .{ .function = 4, .line = plan_line },
        .{ .function = 5, .line = plan_line },
        .{ .function = 5, .line = plan_line + 1 },
    });
    for ([_]Origin{ .platform, .platform, .platform, .platform, .app, .app, .app, .app, .app, .app, .unknown, .unknown }, 0..) |expected, i| {
        try std.testing.expectEqual(expected, o.ofFunction(@intCast(i)));
    }
    // Code without a function of its own: beside the platform's line it is
    // the app's, on it only the function around it tells.
    try std.testing.expectEqual(Origin.app, o.ofCode("main", run_line + 1, .platform));
    try std.testing.expectEqual(Origin.platform, o.ofCode("main", run_line, .platform));
    try std.testing.expectEqual(Origin.unknown, o.ofCode("main", run_line, null));
    // A function without a file is known by its name and its line together.
    const selected = table.get("main").?.get("selected").?[0].first;
    try std.testing.expectEqual(Origin.platform, o.ofName("main", "selected", selected).?);
    try std.testing.expectEqual(null, o.ofName("main", "selected", run_line));
    try std.testing.expectEqual(Origin.app, o.ofName("main", "round_trip", run_line).?);
    try std.testing.expectEqual(null, o.ofName("main", "decode_input_with", run_line));
    // Fuzz.roc is the platform's alone here, whatever the code in it is part of.
    try std.testing.expectEqual(Origin.platform, o.ofCode("Fuzz", 0, .app));
    try std.testing.expectEqual(null, o.ofName("main", "main:133#1", plan_line));
    // A platform that is alone but for closures it may have made is not
    // enough: every program has a main.roc of its own.
    const alone = try find(a, functions[0..3] ++ &[_]Function{.{ .name = "main:133#1", .module = "main", .line = plan_line }}, &.{});
    try std.testing.expectEqual(Origin.unknown, alone.ofFunction(3));
}
