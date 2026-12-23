//! What to do about an error that the command line of `suite`, `report` and
//! `serve` can cause. A command that the advice names is in `arguments`, never
//! in the text, so that a test can run every one of them.
const std = @import("std");

pub const Advice = struct {
    err: anyerror,
    /// The command this advice is for; null for any.
    command: ?[]const u8 = null,
    text: []const u8,
    /// What `arguments` shows, and the arguments to run the same program with.
    label: []const u8 = "",
    arguments: []const []const u8 = &.{},
};

/// The first one that applies counts.
pub const all: []const Advice = &.{
    .{ .err = error.DatabaseExists, .text = "the recording already exists, and a suite never overwrites one. Name another file with --db=FILE, or delete it first" },
    .{ .err = error.DatabaseOpen, .command = "suite", .text = "the recording cannot be created. Check that its folder exists and can be written to" },
    .{ .err = error.DatabaseOpen, .text = "the file cannot be opened. Check that it can be read, and that its folder is not read-only" },
    .{ .err = error.DatabaseMissing, .text = "there is no such file. Check the path of the recording" },
    .{ .err = error.DatabaseBusy, .text = "another program is using the recording. Try again when it has finished" },
    .{ .err = error.DatabaseCorrupt, .text = "the file is not a recording, or it is damaged. A copy of a recording must include its -wal file if there is one" },
    .{ .err = error.UnsupportedSchema, .text = "the file is a database, but not a recording that `suite` made" },
    .{ .err = error.NewerSchema, .text = "a newer release of roc-star made this recording. Open it with a program that was built with that release" },
    .{ .err = error.CannotCompareSchema, .text = "one of the recordings is of roc-star 0.9 or earlier, which does not record enough to compare. Give recordings of 0.10 or later" },
    .{ .err = error.InvalidFailOn, .command = "report", .text = "--fail-on is either loss or none" },
    .{ .err = error.FailOnWithoutAgainst, .text = "--fail-on belongs to a comparison. Name the earlier recording with --against=OLD.sqlite" },
    .{ .err = error.NoMatchingTargets, .command = "report", .text = "the recording has no target of that name. Leave --target out to see all of them" },
    .{ .err = error.NoMatchingTargets, .text = "no target matches. Check the names given to --target and --only", .label = "list the targets", .arguments = &.{"--list-targets"} },
};

pub fn find(command: []const u8, err: anyerror) ?Advice {
    for (all) |one| {
        if (one.err != err) continue;
        if (one.command) |only| if (!std.mem.eql(u8, only, command)) continue;
        return one;
    }
    return null;
}

test "advice names a command only where the tests can run it" {
    for (all) |one| {
        try std.testing.expect((one.label.len > 0) == (one.arguments.len > 0));
        var quoted = std.mem.splitScalar(u8, one.text, '`');
        _ = quoted.next();
        // The one word in code is `suite`, which the user has run.
        while (quoted.next()) |word| : (_ = quoted.next()) try std.testing.expectEqualStrings("suite", word);
    }
    try std.testing.expectEqualStrings("--list-targets", find("suite", error.NoMatchingTargets).?.arguments[0]);
    try std.testing.expectEqual(0, find("report", error.NoMatchingTargets).?.arguments.len);
    try std.testing.expect(find("suite", error.OutOfMemory) == null);
}
