//! Compares what a user can rely on with the promises that are checked.
//!
//! `scripts/check_all.roc` runs this first. It lists the commands, options,
//! metrics, exit codes, verdict and status words, target kinds and the platform
//! functions that make a target, each from the place that decides about it, and
//! fails when tests/behaviours.json names one of them nowhere. It also checks
//! that a promise without a row names a test that exists.
//!
//! An option is a string in the host's source that reads `--name`, `--name=` or
//! `--name=value`, outside a `test`. The parsers compare with such strings, so an option cannot
//! exist without one, and moving or renaming a function changes nothing.
//!
//! What has no such place is left to review: the text of messages, the shape of
//! the report files, and the words of `Model` and `Solve`.

const std = @import("std");
const commands = @import("commands.zig");
const suite = @import("suite_command.zig");
const search = @import("perf/search.zig");
const quality = @import("quality_runner.zig");
const exit_cause = @import("exit_cause.zig");
const verdicts = @import("verdict.zig");
const Allocator = std.mem.Allocator;
const Json = std.json.Value;

/// Strings that read like options and are none of ours for a user: the host
/// passes them to its own processes, or to another program.
const not_offered = [_][]const u8{
    // To a worker, a crash probe or a recording's own checks.
    "--artifact-dir",
    "--drift-sentinel",
    "--goal-dir",
    "--health",
    "--mutant",
    "--print-final-stats",
    "--probe-frame",
    "--probe-inputs-only",
    "--probe-status",
    "--profile-time",
    "--progress-fd",
    "--suite-shrink",
    "--time-limit",
    // To `roc`, `git` or a package tool.
    "--debug",
    "--fuzz",
    "--porcelain",
    "--quiet",
    "--short",
    "--untracked-files",
};

const exposed = [_][]const u8{ "Arbitrary", "Bench", "Fuzz", "Health", "Model", "Solve", "Star", "Target" };

/// What a user can rely on, as tests/behaviours.json names it.
const Inventory = std.array_hash_map.String(void);

const Checker = struct {
    a: Allocator,
    io: std.Io,
    problems: std.ArrayList([]const u8) = .empty,

    fn problem(self: *Checker, comptime format: []const u8, arguments: anytype) !void {
        try self.problems.append(self.a, try std.fmt.allocPrint(self.a, format, arguments));
    }

    fn read(self: *Checker, path: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(32 * 1024 * 1024));
    }
};

pub fn main(init: std.process.Init) !void {
    var self: Checker = .{ .a = init.arena.allocator(), .io = init.io };
    const inventory = try takeInventory(&self);
    const table = try std.json.parseFromSliceLeaky(Json, self.a, try self.read("tests/behaviours.json"), .{});
    const untested = try compare(&self, inventory, table);
    if (init.environ_map.get("ROC_STAR_LIST_PROMISES") != null) for (inventory.keys()) |item| std.debug.print("{s}\n", .{item});
    for (self.problems.items) |line| std.debug.print("{s}\n", .{line});
    if (self.problems.items.len > 0) {
        std.debug.print("\nHow to add a promise: docs/development.adoc#behaviour-tests\n", .{});
        std.process.exit(1);
    }
    std.debug.print("{d} things a user relies on are named in tests/behaviours.json; {d} promises there have no test\n", .{ inventory.count(), untested });
}

fn takeInventory(self: *Checker) !Inventory {
    const a = self.a;
    var found: Inventory = .empty;
    for (commands.target_commands) |name| try found.put(a, try std.fmt.allocPrint(a, "command:{s}", .{name}), {});
    var strings: Inventory = .empty;
    for ([_][]const u8{ "src", "src/perf" }) |folder| {
        var dir = try std.Io.Dir.cwd().openDir(self.io, folder, .{ .iterate = true });
        defer dir.close(self.io);
        var entries = dir.iterate();
        while (try entries.next(self.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig") or std.mem.eql(u8, entry.name, "promises.zig")) continue;
            const text = try self.read(try std.fmt.allocPrint(a, "{s}/{s}", .{ folder, entry.name }));
            try options(a, try a.dupeSentinel(u8, text, 0), &strings);
        }
    }
    var ours: std.ArrayList([]const u8) = .empty;
    each: for (strings.keys()) |name| {
        for (not_offered) |other| if (std.mem.eql(u8, name, other)) continue :each;
        try ours.append(a, name);
    }
    for (not_offered) |name| if (!strings.contains(name)) try self.problem("{s}: src/promises.zig says that it is not offered, and no source has it any more; remove it there", .{name});
    std.mem.sort([]const u8, ours.items, {}, before);
    for (ours.items) |name| try found.put(a, name, {});
    inline for (@typeInfo(search.Metric).@"enum".field_names) |field| try found.put(a, "metric:" ++ comptime search.metricFlag(@field(search.Metric, field)), {});
    var codes: std.ArrayList(u8) = .empty;
    inline for (@typeInfo(suite.Status).@"enum".field_names) |field| try codes.append(a, @field(suite.Status, field).exitCode());
    try codes.appendSlice(a, &.{ quality.interrupted_exit, exit_cause.engine_failure });
    std.mem.sort(u8, codes.items, {}, std.sort.asc(u8));
    for (codes.items) |code| try found.put(a, try std.fmt.allocPrint(a, "exit:{d}", .{code}), {});
    try words(a, &found, "verdict:", verdicts.Verdict);
    try words(a, &found, "status:", suite.Status);
    try words(a, &found, "stopped by:", suite.StopCause);
    try words(a, &found, "mutant:", suite.MutationOutcome);
    try words(a, &found, "suite kind:", suite.Kind);
    for (exposed) |module| {
        const path = try std.fmt.allocPrint(a, "platform/{s}.roc", .{module});
        for (try declared(a, try self.read(path))) |one| {
            const result = one.type[0 .. std.mem.indexOf(u8, one.type, " where ") orelse one.type.len];
            if (std.mem.endsWith(u8, result, "-> Target")) try found.put(a, try std.fmt.allocPrint(a, "{s}.{s}", .{ module, one.name }), {});
            if (!std.mem.eql(u8, module, "Target") or !std.mem.eql(u8, one.name, "Kind")) continue;
            var tags = std.mem.tokenizeAny(u8, one.type, "[], \t");
            while (tags.next()) |tag| try found.put(a, try std.fmt.allocPrint(a, "target kind:{s}", .{tag}), {});
        }
    }
    return found;
}

fn before(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn words(a: Allocator, found: *Inventory, comptime kind: []const u8, comptime Words: type) !void {
    inline for (@typeInfo(Words).@"enum".field_names) |field| try found.put(a, kind ++ field, {});
}

/// Every string that reads like an option, in Zig source outside a `test`.
/// `--max-` begins a limit on a metric, which has a name of its own here.
fn options(a: Allocator, source: [:0]const u8, found: *Inventory) !void {
    var tokens: std.zig.Tokenizer = .init(source);
    var depth: usize = 0;
    var in_test = false;
    while (true) {
        const token = tokens.next();
        switch (token.tag) {
            .eof => return,
            .keyword_test => if (depth == 0) {
                in_test = true;
            },
            .l_brace => depth += 1,
            .r_brace => {
                depth -|= 1;
                if (depth == 0) in_test = false;
            },
            .string_literal => if (!in_test) {
                const text = source[token.loc.start + 1 .. token.loc.end - 1];
                if (optionName(text)) |name| try found.put(a, if (std.mem.eql(u8, name, "--max-")) "--max-METRIC" else name, {});
            },
            else => {},
        }
    }
}

fn optionName(text: []const u8) ?[]const u8 {
    if (text.len < 3 or !std.mem.startsWith(u8, text, "--") or !std.ascii.isLower(text[2])) return null;
    if (std.mem.indexOfAny(u8, text, " \\") != null) return null;
    const name = text[0 .. std.mem.indexOfScalar(u8, text, '=') orelse text.len];
    for (name[2..]) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return null;
    return name;
}

const Declared = struct { name: []const u8, type: []const u8 };

/// The annotations of a module's own names. `roc fmt`, which the checks
/// require, puts each at one tab, before the line that defines the name.
fn declared(a: Allocator, source: []const u8) ![]const Declared {
    var list: std.ArrayList(Declared) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len < 2 or line[0] != '\t' or line[1] == '\t' or line[1] == '#') continue;
        const colon = std.mem.indexOf(u8, line, " :") orelse continue;
        const name = line[1..colon];
        if (name.len == 0 or std.mem.indexOfAny(u8, name, " ={(\"") != null) continue;
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(a, std.mem.trim(u8, line[colon + 2 ..], " \t"));
        // A type that goes on over more lines has them further in, or closes
        // a bracket.
        while (lines.peek()) |next| {
            const more = std.mem.trimEnd(u8, next, "\r");
            if (more.len < 2 or more[0] != '\t' or (more[1] != '\t' and std.mem.indexOfScalar(u8, "}])-", more[1]) == null)) break;
            _ = lines.next();
            try text.append(a, ' ');
            try text.appendSlice(a, std.mem.trim(u8, more, " \t"));
        }
        try list.append(a, .{ .name = name, .type = text.items });
    }
    return list.items;
}

/// Report what the table does not name, and what it names wrongly. Returns how
/// many promises it says are not tested.
fn compare(self: *Checker, inventory: Inventory, table: Json) !usize {
    var named: Inventory = .empty;
    for (listOf(table, "rows")) |row| {
        const id = textOf(row, "id") orelse "a row";
        var command = false;
        const run = listOf(row, "run");
        for (run) |argument| {
            const text = switch (argument) {
                .string => |text| text,
                else => continue,
            };
            const word = text[0 .. std.mem.indexOfScalar(u8, text, '=') orelse text.len];
            if (optionName(word)) |option| {
                try named.put(self.a, option, {});
                if (metricOf(option)) |metric| {
                    try named.put(self.a, "--max-METRIC", {});
                    try named.put(self.a, try std.fmt.allocPrint(self.a, "metric:{s}", .{metric}), {});
                }
            } else if (!command) {
                command = true;
                try named.put(self.a, try std.fmt.allocPrint(self.a, "command:{s}", .{text}), {});
            }
        }
        if (row.object.get("exit")) |exit| if (exit == .integer) try named.put(self.a, try std.fmt.allocPrint(self.a, "exit:{d}", .{exit.integer}), {});
        try addNames(self, inventory, &named, id, row);
        if (row.object.get("known_defect")) |defect| {
            const issue = defect.object.get("issue");
            if (issue == null or issue.? != .integer) try self.problem("{s}: a known defect needs the number of its issue, `\"issue\": N`", .{id});
        }
    }
    var untested: usize = 0;
    for (listOf(table, "without_row")) |entry| {
        const id = textOf(entry, "id") orelse "an entry of `without_row`";
        try addNames(self, inventory, &named, id, entry);
        const tests = listOf(entry, "tests");
        const reason = textOf(entry, "untested");
        if ((tests.len > 0) == (reason != null)) {
            try self.problem("{s}: a promise without a row has either `tests`, a list of {{\"file\", \"name\"}}, or `untested`, the reason why nothing tests it", .{id});
        }
        if (reason) |why| {
            untested += 1;
            if (std.mem.trim(u8, why, " ").len == 0) try self.problem("{s}: `untested` gives no reason", .{id});
        }
        for (tests) |one| try checkReference(self, id, table, one);
    }
    for (inventory.keys()) |item| if (!named.contains(item)) {
        const row = if (std.mem.startsWith(u8, item, "--") or std.mem.startsWith(u8, item, "command:") or std.mem.startsWith(u8, item, "exit:")) "uses it" else "has it in `names`";
        try self.problem("{s}: a user can rely on this, and no promise names it. Add a row to tests/behaviours.json that {s}, or an entry to its `without_row` with it in `names` and the test in `tests`", .{ item, row });
    };
    return untested;
}

/// The metric of a limit such as `--max-allocs-per-byte`.
fn metricOf(option: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, option, "--max-")) return null;
    const rest = option["--max-".len..];
    const name = if (std.mem.endsWith(u8, rest, "-per-byte")) rest[0 .. rest.len - "-per-byte".len] else rest;
    return if (search.metricFromFlag(name) != null) name else null;
}

fn addNames(self: *Checker, inventory: Inventory, named: *Inventory, id: []const u8, entry: Json) !void {
    for (listOf(entry, "names")) |name| {
        if (name != .string or !inventory.contains(name.string)) {
            try self.problem("{s}: `names` has {s}, which is nothing a user can rely on now; correct or remove it", .{ id, if (name == .string) name.string else "something that is no text" });
            continue;
        }
        try named.put(self.a, name.string, {});
    }
}

/// A test that a promise names must exist: `{"row": ID}` in the same table, or
/// `{"file": PATH, "name": NAME}`. The name is a `test` in Zig, or a step that a
/// Zig program without tests names in quotes, and a definition in Roc. The
/// `expect`s of Roc have no name, so a file of them stands alone.
fn checkReference(self: *Checker, id: []const u8, table: Json, one: Json) !void {
    if (textOf(one, "row")) |wanted| {
        for (listOf(table, "rows")) |row| if (std.mem.eql(u8, textOf(row, "id") orelse "", wanted)) return;
        return self.problem("{s}: there is no row {s}", .{ id, wanted });
    }
    const path = textOf(one, "file") orelse return self.problem("{s}: an entry of `tests` needs a `file` or a `row`", .{id});
    const source = self.read(path) catch return self.problem("{s}: there is no file {s}", .{ id, path });
    const name = textOf(one, "name") orelse {
        if (std.mem.endsWith(u8, path, ".zig") and hasTest(source, null)) return self.problem("{s}: {s} has tests with names; say which", .{ id, path });
        return;
    };
    const found = if (!std.mem.endsWith(u8, path, ".zig"))
        defines(source, name, "", " =")
    else if (hasTest(source, null))
        hasTest(source, name)
    else
        std.mem.indexOf(u8, source, try std.fmt.allocPrint(self.a, "\"{s}\"", .{name})) != null;
    if (!found) try self.problem("{s}: {s} has no test `{s}`", .{ id, path, name });
}

/// Whether Zig source has a test of this name, or any test.
fn hasTest(source: []const u8, name: ?[]const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "test \"")) continue;
        const wanted = name orelse return true;
        if (std.mem.startsWith(u8, line[6..], wanted) and std.mem.startsWith(u8, line[6 + wanted.len ..], "\" {")) return true;
    }
    return false;
}

/// Whether a line, which may be indented, is `prefix ++ name ++ suffix ...`.
fn defines(source: []const u8, name: []const u8, prefix: []const u8, suffix: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " \t");
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const rest = line[prefix.len..];
        if (std.mem.startsWith(u8, rest, name) and std.mem.startsWith(u8, rest[name.len..], suffix)) return true;
    }
    return false;
}

fn listOf(value: Json, key: []const u8) []const Json {
    const found = (if (value == .object) value.object.get(key) else null) orelse return &.{};
    return if (found == .array) found.array.items else &.{};
}

fn textOf(value: Json, key: []const u8) ?[]const u8 {
    const found = (if (value == .object) value.object.get(key) else null) orelse return null;
    return if (found == .string) found.string else null;
}

test "an option is a whole string outside a test, and a function's name is nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var found: Inventory = .empty;
    try options(arena.allocator(),
        \\// "--in-a-comment"
        \\fn renamed(arg: []const u8) bool {
        \\    if (startsWith(arg, "--max-") or startsWith(arg, "--time=")) return true;
        \\    print("--in-a-message needs a value", .{});
        \\    return eql(arg, "--timer=ticker") or eql(arg, "--") or eql(arg, "-v");
        \\}
        \\test "x" {
        \\    if (true) { _ = "--in-a-test"; }
        \\}
        \\const last = "--last";
    , &found);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "--max-METRIC", "--time", "--timer", "--last" }), found.keys());
}

test "a type on more than one line is read whole, and only a module's own names count" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const found = try declared(arena.allocator(), "\tone : Spec -> Target\n\tone = |spec| {\n\t\tinner : U8 -> Target\n\t}\n\ttwo! : {\n\t\tname : Str,\n\t} -> Target\n\t## three : Target\n\tkinds : [A, B]\r\n");
    try std.testing.expectEqual(3, found.len);
    try std.testing.expectEqualStrings("one", found[0].name);
    try std.testing.expectEqualStrings("{ name : Str, } -> Target", found[1].type);
    try std.testing.expectEqualStrings("[A, B]", found[2].type);
}

test "what no promise names, and what a promise names wrongly, is said" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var inventory: Inventory = .empty;
    for ([_][]const u8{ "command:cost", "--max-METRIC", "metric:allocs", "exit:1", "--new", "target kind:New" }) |item| try inventory.put(a, item, {});
    var self: Checker = .{ .a = a, .io = std.testing.io };
    const table = try std.json.parseFromSliceLeaky(Json, a,
        \\{"rows": [{"id": "A", "run": ["--target=x", "cost", "--max-allocs-per-byte=1"], "exit": 1, "known_defect": {"waits_for": "a fix"}}],
        \\ "without_row": [
        \\  {"id": "B", "names": ["--gone"], "tests": [{"row": "A"}, {"row": "Z"}, {"file": "src/none.zig"}]},
        \\  {"id": "C", "untested": "only noise shows it"},
        \\  {"id": "D"},
        \\  {"id": "E", "untested": " "}]}
    , .{});
    try std.testing.expectEqual(2, try compare(&self, inventory, table));
    const expected = [_][]const u8{ "A: a known defect needs", "B: `names` has --gone", "B: there is no row Z", "B: there is no file src/none.zig", "D: a promise without a row has either", "E: `untested` gives no reason", "--new: a user can rely on this", "target kind:New: a user can rely on this" };
    try std.testing.expectEqual(expected.len, self.problems.items.len);
    for (expected, self.problems.items) |start, line| try std.testing.expect(std.mem.startsWith(u8, line, start));
}

test "a named test must be there under that name" {
    try std.testing.expect(hasTest("test \"it holds\" {\n", "it holds"));
    try std.testing.expect(!hasTest("test \"it holds twice\" {\n// test \"it holds\" {\n", "it holds"));
    try std.testing.expect(defines("\tstep! = |x| x\n", "step!", "", " ="));
    try std.testing.expect(!defines("\tstep_two! = |x| step!(x)\n", "step!", "", " ="));
}
