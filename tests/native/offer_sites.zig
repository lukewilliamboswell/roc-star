//! Where the source offers a command, and what makes each of those places offer
//! it. `unlisted` compares this list with src/, so that a new place fails
//! tests/native/offered_commands.zig until a scenario there reaches it.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Mode = enum { console, agent };

/// One line of the source that offers a command.
pub const Site = struct {
    file: []const u8,
    function: []const u8,
    /// A part of the line that no other such line of the function has.
    line: []const u8,
    /// The scenario that shows the command, and in which output.
    scenario: []const u8,
    mode: Mode,
    /// What the output says in front of the command.
    label: []const u8,
    /// A part of the command, where one label stands for several.
    has: []const u8 = "",
};

/// Functions that build a command for others. Their callers offer it.
const builders = [_][]const u8{ "agentCommand", "benchCommand", "acceptCommand", "rerunCommand", "replayCommand" };

/// The same for the rows of a recording, whose callers are in `calls`.
const row_builders = [_][]const u8{ "add", "addRow" };

/// Calls that make the text of a command.
const calls = [_][]const u8{ "commands.line(", "commands.text(", "commands.rebuild(", "input.add(", "addRow(arena, target, .{" } ++ callsOf(builders);

fn callsOf(comptime names: anytype) [names.len][]const u8 {
    var out: [names.len][]const u8 = undefined;
    for (names, &out) |name, *one| one.* = name ++ "(";
    return out;
}

/// The scenarios of whole suites, whose recordings the runner makes.
pub const failures_report = "report the failures";
pub const lead_report = "report a lead";

/// The scenario of a command that the rows of a recording hold: its label
/// starts with what the command acts on.
pub const recording = "recording";

fn row(function: []const u8, line: []const u8, label: []const u8) Site {
    return .{ .file = "src/recorded_commands.zig", .function = function, .line = line, .scenario = recording, .mode = .agent, .label = label };
}

fn quality(function: []const u8, line: []const u8, scenario: []const u8, mode: Mode, label: []const u8) Site {
    return .{ .file = "src/quality_runner.zig", .function = function, .line = line, .scenario = scenario, .mode = mode, .label = label };
}

fn suite(function: []const u8, line: []const u8, scenario: []const u8, mode: Mode, label: []const u8, has: []const u8) Site {
    return .{ .file = "src/suite_command.zig", .function = function, .line = line, .scenario = scenario, .mode = mode, .label = label, .has = has };
}

fn at(file: []const u8, function: []const u8, line: []const u8, scenario: []const u8, mode: Mode, label: []const u8) Site {
    return .{ .file = file, .function = function, .line = line, .scenario = scenario, .mode = mode, .label = label };
}

pub const all = [_]Site{
    row("rows", "Replay the input that reached this goal", "goal: Replay the input that reached this goal"),
    row("rows", "Show the input that reached this goal", "goal: Show the input that reached this goal"),
    row("rows", "Keep this input as an example", "goal: Keep this input as an example"),
    row("rows", "Replay the input kept as a lead", "target: Replay the input kept as a lead"),
    row("rows", "Show the input kept as a lead", "target: Show the input kept as a lead"),
    row("rows", "Replay this example", "example: Replay this example"),
    row("rows", "Show this example's input", "example: Show this example's input"),
    row("rows", "Replay this input", "example: Replay this input"),
    row("rows", "Show this input", "example: Show this input"),
    row("rows", "Run this target again", "target: Run this target again"),
    row("findingRows", "Replay this failure", "finding: Replay this failure"),
    row("findingRows", "Show the failing input", "finding: Show the failing input"),
    row("findingRows", "Find a smaller failing input", "finding: Find a smaller failing input"),
    row("findingRows", "Keep this input as an example", "finding: Keep this input as an example"),
    row("frontierRows", "Replay this costly input", "frontier: Replay this costly input"),
    row("frontierRows", "Show this costly input", "frontier: Show this costly input"),
    row("frontierRows", "Find a smaller input that costs as much", "frontier: Find a smaller input that costs as much"),
    row("frontierRows", "Keep this input as an example", "frontier: Keep this input as an example"),

    at("src/main.zig", "refuseTraceCampaign", "doc.command(one.label", "run a trace target", .agent, "check one recording"),
    at("src/main.zig", "refuseTraceCampaign", "writeErr(", "run a trace target", .console, "check one recording"),
    at("src/main.zig", "printStandaloneVerdict", "\"--serve\"", "check a model", .console, "record the evidence and open it"),
    at("src/main.zig", "refuseBenchTargets", "doc.command(", "replay with a benchmark", .agent, "measure it"),
    at("src/main.zig", "refuseBenchTargets", "writeErr(", "replay with a benchmark", .console, "Measure it"),
    at("src/main.zig", "selectTarget", "\"suite\"", "replay without a property", .console, "roc-star: nothing was checked: this suite has no property targets; run it with"),

    quality("nothingNext", "\"measure it\"", "check a benchmark", .console, "To measure it"),
    quality("nothingNext", "\"search for a failing input\"", "check without an example", .console, "To search for a failing input"),
    quality("describeFailure", "\"search for longer\"", "miss a goal", .console, "search for longer"),
    quality("failureOn", "\"replay it\"", "find a crash", .console, "replay it"),
    quality("failureOn", "\"find a smaller input\"", "find a crash", .console, "find a smaller input"),
    quality("failureOn", "\"keep it as an example\"", "find a crash", .console, "keep it as an example"),
    quality("agentWorstCases", "\"profile\"", "look for the worst input", .agent, "find where the cost is"),
    quality("agentWorstCases", "\"minimize\"", "look for the worst input", .agent, "shrink it keeping the cost"),
    quality("agentBaseline", "\"profile\"", "exceed the baseline", .agent, "see where `seed` allocates"),
    quality("agentBaseline", "raise the ceilings", "exceed the baseline", .agent, "if the increase is intended, raise the ceilings"),
    quality("agentBaseline", "record ceilings for them", "change an example", .agent, "record ceilings for them"),
    quality("formatAgentReport", "binary decode failed", "replay an undecodable input", .agent, "binary decode failed (decode_malformed) before running the property; re-encode or regenerate the saved witness"),
    quality("formatAgentReport", "replayArguments(allocator, report, example.input_path)", "check a bad example", .agent, "reproduce"),
    quality("formatAgentReport", "example.finding_kind.?, \"performance_budget\"", "check a costly example", .agent, "find where the cost is"),
    quality("formatAgentReport", "many inputs broke this limit together", "grow too fast", .agent, "reproduce: many inputs broke this limit together, so no replay of one can; run the search again"),
    quality("formatAgentReport", "- reproduce: `{s}`\\n\", .{agentCommand(allocator, target, concat(allocator, replayArguments(allocator, report, path)", "find a crash", .agent, "reproduce"),
    quality("formatAgentReport", "- minimize: ", "find a crash", .agent, "minimize"),
    quality("formatAgentReport", "measure its costs", "find a costly input", .agent, "measure its costs"),
    quality("formatAgentReport", "find where the cost is: `{s}`\\n\", .{agentCommand(allocator, target, &.{ \"profile\", path", "find a costly input", .agent, "find where the cost is"),
    quality("formatAgentReport", "keep it as an example after the fix", "find a crash", .agent, "keep it as an example after the fix"),
    quality("formatAgentReport", "searches beyond them", "check an example", .agent, "check runs only the declared examples"),
    quality("formatAgentReport", "records one", "check an example", .agent, "no allocation baseline for this host and profile, so allocation changes are not compared"),
    quality("formatAgentReport", "rebuild after a change", "check an example", .agent, "rebuild after a change, to a new file"),
    quality("formatAgentReport", "tighten the allocation baseline", "improve on the baseline", .agent, "tighten the allocation baseline to 1 lower value"),
    quality("formatAgentReport", "re-run", "check an example", .agent, "re-run"),
    quality("findingCommand", "\"replay\", output", "minimize a failure", .console, "replay it"),
    quality("findingCommand", "\"replay\", other.path", "minimize a failure", .console, "replay the other"),
    quality("printFindingRun", "\"replay\", run.output", "minimize a failure", .agent, "reproduce"),
    quality("printFindingRun", "\"replay\", other.path", "minimize a failure", .agent, "reproduce"),
    quality("printFindingRun", "re-run", "minimize a failure", .agent, "re-run"),

    suite("failCmd", "const command = ", "name no target", .agent, "list the targets", ""),
    suite("failCmd", "inspect CLI usage", "name no target", .agent, "inspect CLI usage", ""),

    at("src/suite_compare.zig", "compare", "read what NEW found", "compare two recordings", .agent, "read what NEW found"),

    at("src/trace_validate.zig", "printVerdict", "replayCommand(", "validate a broken run", .console, "repeat without the database"),
    at("src/trace_validate.zig", "printAgent", "replayCommand(", "validate a broken run", .agent, "reproduce without the database"),
    at("src/trace_validate.zig", "printAgent", "re-run", "validate a broken run", .agent, "re-run"),

    quality("formatAgentReport", "explore longer", "miss a goal", .agent, "to reach them: explore longer"),
    quality("formatAgentReport", "run it on its own", "stop at the memory of the process", .agent, "run it on its own"),
    quality("formatAgentReport", "check runs only the declared recordings", "check a recording", .agent, "check runs only the declared recordings"),
    quality("checkAndExplore", "acceptCommand(allocator, target, true, false)", "accept above the baseline", .console, "To raise them, if the increase is intended"),
    quality("checkAndExplore", "acceptCommand(allocator, target, false, false)", "check an example", .console, "next_command"),
    quality("checkAndExplore", "comparison.exceeded.len != 0, false)", "exceed the baseline", .console, "If the increase is intended, raise the baseline"),

    suite("renderSuiteReport", "re-run suite (agent)", failures_report, .agent, "re-run suite (agent)", ""),
    suite("renderSuiteReport", "inspect saved report JSON", failures_report, .agent, "inspect saved report JSON", ""),
    suite("renderSuiteReport", "open browser report", failures_report, .agent, "open browser report", ""),
    suite("verifyCommands", "witness,", lead_report, .agent, "verify_fix", "--witness="),
    suite("verifyCommands", "finding }", failures_report, .agent, "verify_fix", "--finding="),
    suite("verifyCommands", "rerunArguments(", failures_report, .agent, "verify_fix", "--only="),
    suite("renderNext", "open the report", "find a crash in a suite", .console, "open the report", ""),

    at("src/perf/bench_command.zig", "formatAgent", "fc.w.name", "measure a crash", .agent, "re-check"),
    at("src/perf/bench_command.zig", "formatAgent", "const again", "measure a growth", .agent, "re-check"),
    at("src/perf/bench_command.zig", "formatAgent", "commands.rebuild(", "profile a workload", .agent, "rebuild after a change, to a fresh path (macOS can kill a binary replaced in place)"),
    at("src/perf/bench_command.zig", "formatAgent", "re-run every workload", "measure a growth", .agent, "re-run every workload"),
    at("src/perf/report.zig", "agentSummary", "const rerun", "profile a slow target", .agent, "re-run"),
    at("src/perf/report.zig", "agentSummary", "rebuild after a change", "profile a slow target", .agent, "rebuild after a change, to a fresh path"),
    at("src/perf/search.zig", "costAgent", "re-run", "measure a cost", .agent, "re-run"),
    at("src/perf/search.zig", "costAgent", "reproduce", "measure a cost", .agent, "reproduce"),
    at("src/perf/report.zig", "agentSummary", "find the worst input of each size", "profile a slow target", .agent, "find the worst input of each size"),
};

const Offer = struct { file: []const u8, number: usize, function: []const u8, line: []const u8 };

fn nameOf(line: []const u8) ?[]const u8 {
    var words = std.mem.trimStart(u8, line, " ");
    for ([_][]const u8{ "pub ", "inline " }) |word| if (std.mem.startsWith(u8, words, word)) {
        words = words[word.len..];
    };
    if (!std.mem.startsWith(u8, words, "fn ")) return null;
    const open = std.mem.indexOfScalar(u8, words, '(') orelse return null;
    return words[3..open];
}

fn offers(line: []const u8) bool {
    for (calls) |call| {
        const start = std.mem.indexOf(u8, line, call) orelse continue;
        if (start == 0 or !std.ascii.isAlphanumeric(line[start - 1])) return true;
    }
    return false;
}

fn builds(function: []const u8) bool {
    for (builders ++ row_builders) |name| if (std.mem.eql(u8, name, function)) return true;
    return false;
}

/// The lines of `source` that offer a command, outside its tests. `zig fmt`
/// ends a function or a test of the file at the first brace without an indent.
fn scan(arena: Allocator, file: []const u8, source: []const u8, out: *std.ArrayList(Offer)) !void {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var function: []const u8 = "";
    var outer: []const u8 = "";
    var in_test = false;
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "test \"") or std.mem.startsWith(u8, line, "test {")) in_test = !std.mem.endsWith(u8, line, "}");
        if (std.mem.eql(u8, line, "}")) in_test = false;
        // A function in a function, such as a comparison, does not name a site.
        if (nameOf(line)) |name| {
            const indent = line.len - std.mem.trimStart(u8, line, " ").len;
            if (indent == 0) outer = name;
            if (indent <= 4) function = if (indent == 0) name else if (outer.len > 0) outer else name;
            continue;
        }
        if (std.mem.eql(u8, line, "}")) outer = "";
        if (in_test or std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "//")) continue;
        if (offers(line) and !builds(function)) try out.append(arena, .{ .file = file, .number = number, .function = function, .line = line });
    }
}

/// What the list lacks and what it has too much, as text to print. Run from
/// the root of the repository.
pub fn unlisted(arena: Allocator, io: std.Io) ![]const []const u8 {
    var found: std.ArrayList(Offer) = .empty;
    var folder = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer folder.close(io);
    var walker = try folder.walk(arena);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig") or std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
        const file = try std.fmt.allocPrint(arena, "src/{s}", .{entry.path});
        std.mem.replaceScalar(u8, file, '\\', '/');
        try scan(arena, file, try folder.readFileAlloc(io, entry.path, arena, .limited(16 << 20)), &found);
    }
    return compare(arena, found.items, &all);
}

fn compare(arena: Allocator, found: []const Offer, sites: []const Site) ![]const []const u8 {
    var problems: std.ArrayList([]const u8) = .empty;
    for (found) |offer| {
        var fits: usize = 0;
        for (sites) |site| fits += @intFromBool(isAt(site, offer));
        if (fits == 0) try problems.append(arena, try std.fmt.allocPrint(arena, "{s}:{d} in {s} offers a command that no scenario shows:\n  {s}", .{ offer.file, offer.number, offer.function, std.mem.trim(u8, offer.line, " ") }));
        if (fits > 1) try problems.append(arena, try std.fmt.allocPrint(arena, "{s}:{d} fits {d} entries of tests/native/offer_sites.zig", .{ offer.file, offer.number, fits }));
    }
    for (sites) |site| {
        var fits: usize = 0;
        for (found) |offer| fits += @intFromBool(isAt(site, offer));
        if (fits != 1) try problems.append(arena, try std.fmt.allocPrint(arena, "tests/native/offer_sites.zig names {s} {s} `{s}`, and {d} lines there fit", .{ site.file, site.function, site.line, fits }));
    }
    return problems.items;
}

fn isAt(site: Site, offer: Offer) bool {
    return std.mem.eql(u8, site.file, offer.file) and std.mem.eql(u8, site.function, offer.function) and std.mem.indexOf(u8, offer.line, site.line) != null;
}

/// The scan reads what it should: a new line is reported, a line of a test is
/// not, and neither is a line of a function that builds commands for others.
pub fn verify(arena: Allocator) !void {
    var found: std.ArrayList(Offer) = .empty;
    try scan(arena, "a.zig",
        \\fn agentCommand() void {
        \\    return commands.line(a, argv);
        \\}
        \\fn old() void {
        \\    doc.command("one", commands.line(a, argv));
        \\    doc.command("two", quality.agentCommand(a, argv));
        \\}
        \\test "a test" {
        \\    _ = commands.line(a, argv);
        \\}
    , &found);
    const one: Site = .{ .file = "a.zig", .function = "old", .line = "\"one\"", .scenario = "", .mode = .agent, .label = "" };
    var two = one;
    two.line = "\"two\"";
    var gone = one;
    gone.line = "\"three\"";
    if (found.items.len != 2) return error.ScanMissesOffers;
    if ((try compare(arena, found.items, &.{ one, two })).len != 0) return error.ListedOfferReported;
    if ((try compare(arena, found.items, &.{one})).len != 1) return error.NewOfferNotReported;
    if ((try compare(arena, found.items, &.{ one, two, gone })).len != 1) return error.StaleSiteNotReported;
}
