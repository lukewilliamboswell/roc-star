//! An application that leaks. A Roc program frees what it allocates unless its
//! compiler has a bug, so this one takes the place of a compiled Roc program
//! and calls the host as one would. scripts/test_leaks.roc links it with the
//! host and runs the commands.
const abi = @import("abi");

const Kept = enum(u64) {
    /// Frees what it allocates.
    frees,
    /// Never frees an allocation.
    keeps,
    /// Frees one allocation from before the input, and keeps a larger one: as
    /// many allocations are live as before, but more bytes.
    swaps,
};
const names = [_][]const u8{ "frees", "keeps", "swaps" };

var host: abi.RocHost = .{
    .env = @ptrFromInt(1),
    .roc_alloc = &alloc,
    .roc_dealloc = &dealloc,
    .roc_realloc = &realloc,
    .roc_dbg = &message,
    .roc_expect_failed = &message,
    .roc_crashed = &message,
};
fn alloc(_: *abi.RocHost, length: usize, alignment: usize) callconv(.c) *anyopaque {
    return abi.roc_alloc(length, alignment);
}
fn dealloc(_: *abi.RocHost, pointer: *anyopaque, alignment: usize) callconv(.c) void {
    abi.roc_dealloc(pointer, alignment);
}
fn realloc(_: *abi.RocHost, pointer: *anyopaque, length: usize, alignment: usize) callconv(.c) *anyopaque {
    return abi.roc_realloc(pointer, length, alignment);
}
fn message(_: *abi.RocHost, bytes: [*]const u8, length: usize) callconv(.c) void {
    abi.roc_crashed(bytes, length);
}

/// The host counts references to the target. A count of zero is a constant,
/// which it never changes or frees.
var built: extern struct { count: isize align(16) = 0, target: [1024]u8 align(8) = @splat(0) } = .{};
var held: *anyopaque = undefined;
var held_length: usize = 8;

export fn roc_star_build() callconv(.c) *abi.Target {
    held = abi.roc_alloc(held_length, 8);
    return @ptrCast(@alignCast(&built.target));
}

export fn roc_star_run(_: *abi.Target, index: u64, input: abi.RocListWith(u8, false)) callconv(.c) u8 {
    // The platform measures the whole property under this name.
    const scope = abi.roc_star_scope_start(.fromSlice("$property", &host));
    const block = abi.roc_alloc(24, 8);
    switch (@as(Kept, @fromBackingInt(@intCast(index)))) {
        .frees => abi.roc_dealloc(block, 8),
        .keeps => {},
        .swaps => {
            abi.roc_dealloc(block, 8);
            abi.roc_dealloc(held, 8);
            held_length += 8;
            held = abi.roc_alloc(held_length, 8);
        },
    }
    _ = abi.roc_star_scope_finish(scope);
    input.decref(&host);
    return 0;
}

export fn roc_star_target_count(_: *abi.Target) callconv(.c) u64 {
    return names.len;
}
export fn roc_star_name(_: *abi.Target, index: u64) callconv(.c) abi.RocStr {
    return .fromSlice(names[@intCast(index)], &host);
}
export fn roc_star_kind(_: *abi.Target, _: u64) callconv(.c) abi.FuzzMutantsOrModelExploreOrModelMutantsOrPropertyOrScenarioOrSolveOrTraceOrWorkload {
    return .property;
}
export fn roc_star_example_count(_: *abi.Target, _: u64) callconv(.c) u64 {
    return 1;
}
export fn roc_star_example(_: *abi.Target, _: u64, _: u64) callconv(.c) @typeInfo(@TypeOf(abi.roc_star_example)).@"fn".return_type.? {
    return .{ .name = .fromSlice("one byte", &host), .revision = .fromSlice("1", &host), .shown_sha256 = .empty(), .bytes = .fromSlice("a", &host) };
}
export fn roc_star_show(_: *abi.Target, _: u64, input: abi.RocListWith(u8, false)) callconv(.c) abi.RocStr {
    input.decref(&host);
    return .fromSlice("shown", &host);
}
export fn roc_star_goals(_: *abi.Target, _: u64) callconv(.c) abi.RocList(abi.RocStr) {
    return .empty();
}
export fn roc_star_budgets(_: *abi.Target, _: u64) callconv(.c) @typeInfo(@TypeOf(abi.roc_star_budgets)).@"fn".return_type.? {
    return .empty();
}
export fn roc_star_paired_target(_: *abi.Target, _: u64) callconv(.c) abi.RocStr {
    return .empty();
}
export fn roc_star_mutant_count(_: *abi.Target, _: u64) callconv(.c) u64 {
    return 0;
}
export fn roc_star_bench_floor() callconv(.c) u8 {
    return 0;
}

// Nothing asks a property for these.
export fn roc_star_mutant_name(_: *abi.Target, _: u64, _: u64) callconv(.c) abi.RocStr {
    unreachable;
}
export fn roc_star_mutant_seconds(_: *abi.Target, _: u64) callconv(.c) u64 {
    unreachable;
}
export fn roc_star_mutant_target(_: *abi.Target, _: u64, _: u64) callconv(.c) *abi.Target {
    unreachable;
}
export fn roc_star_plan(_: *abi.Target, _: u64) callconv(.c) @typeInfo(@TypeOf(abi.roc_star_plan)).@"fn".return_type.? {
    unreachable;
}
