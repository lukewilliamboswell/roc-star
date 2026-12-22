//! The search of `minimize`: which smaller inputs it tries, in which order,
//! and when it is done.
//!
//! `candidate` lists the inputs that are one change smaller than the current
//! one. The list depends on nothing but the current input, so "every one of
//! them was tried" is a fact, and it ends the search. A few random changes
//! follow the list, because some failures need two changes at once that it
//! does not have.
//!
//! A worker process tries the candidates one after another (`work`) and keeps
//! its place in a file that it shares with the supervisor (`Shared`). A
//! candidate that fails ends the process, and the supervisor reads the place,
//! makes the same candidate again and judges it in a process of its own
//! (`Engine.minimize` in quality_runner.zig).

const std = @import("std");
const native = @import("native.zig");

/// The bytes that say how to read an input (platform/Binary.roc). A change of
/// them gives another value, not a smaller one, so no candidate has it.
fn frameLength(input: []const u8) usize {
    return if (input.len >= 5 and std.mem.eql(u8, input[0..3], "RFZ")) 5 else 0;
}

/// Whether `a` is a better result than `b`: it is shorter. Every accepted
/// candidate is better than the input before it, so the search ends.
fn better(a: []const u8, b: []const u8) bool {
    return a.len < b.len;
}

const List = struct {
    count: *const fn (n: usize) usize,
    /// Write the candidate to `out`, which has room for the payload, and give
    /// its length. Null when this place in the list has none of its own.
    make: *const fn (index: usize, payload: []const u8, out: []u8) ?usize,
};

/// In the order in which they are tried. The ones that remove most come first.
const lists = [_]List{
    .{ .count = &Aligned.count, .make = &Aligned.make },
    .{ .count = &Anywhere.count, .make = &Anywhere.make },
    .{ .count = &Prefixed.count, .make = &Prefixed.make },
    .{ .count = &Pairs.count, .make = &Pairs.make },
    .{ .count = &Exchanged.count, .make = &Exchanged.make },
};

/// The size of each block that is removed, by its place, largest first.
fn powerOfTwo(place: usize, n: usize) usize {
    return @as(usize, 1) << @intCast(std.math.log2_int(usize, n) - place);
}

/// Remove one of the blocks into which the input is divided.
const Aligned = struct {
    fn count(n: usize) usize {
        if (n == 0) return 0;
        var total: usize = 0;
        for (0..std.math.log2_int(usize, n) + 1) |place| total += std.math.divCeil(usize, n, powerOfTwo(place, n)) catch unreachable;
        return total;
    }

    fn make(index: usize, payload: []const u8, out: []u8) ?usize {
        const block = find(index, payload.len);
        return remove(payload, out, block.at, @min(block.size, payload.len - block.at));
    }

    const Block = struct { at: usize, size: usize };

    fn find(index: usize, n: usize) Block {
        var left = index;
        var place: usize = 0;
        while (true) : (place += 1) {
            const size = powerOfTwo(place, n);
            const blocks = std.math.divCeil(usize, n, size) catch unreachable;
            if (left < blocks) return .{ .at = left * size, .size = size };
            left -= blocks;
        }
    }

    /// Where the search goes on in a payload of `n` bytes after it removed
    /// `block`: at what is now in the same place.
    fn after(block: Block, n: usize) usize {
        var before: usize = 0;
        if (n == 0) return 0;
        for (0..std.math.log2_int(usize, n) + 1) |place| {
            const size = powerOfTwo(place, n);
            const blocks = std.math.divCeil(usize, n, size) catch unreachable;
            if (size == block.size) return before + @min(block.at / size, blocks - 1);
            before += blocks;
        }
        return 0;
    }
};

/// Remove a block that starts anywhere: of every size from a small input, and
/// of 1, 2, 4, ... bytes from a longer one.
const Anywhere = struct {
    const small = 64;

    fn sizes(n: usize) usize {
        return if (n == 0) 0 else if (n <= small) n else std.math.log2_int(usize, n) + 1;
    }

    fn sizeOf(place: usize, n: usize) usize {
        return if (n <= small) n - place else powerOfTwo(place, n);
    }

    fn count(n: usize) usize {
        var total: usize = 0;
        for (0..sizes(n)) |place| total += n - sizeOf(place, n) + 1;
        return total;
    }

    fn make(index: usize, payload: []const u8, out: []u8) ?usize {
        var at = index;
        var place: usize = 0;
        while (true) : (place += 1) {
            const size = sizeOf(place, payload.len);
            const offsets = payload.len - size + 1;
            if (at < offsets) {
                // `Aligned` has it.
                if (at % size == 0 and std.math.isPowerOfTwo(size)) return null;
                return remove(payload, out, at, size);
            }
            at -= offsets;
        }
    }
};

/// Lower a byte and remove data next to it, for a length and what it counts:
/// `k` lower and `k` bytes fewer, or one lower and an item of `k` bytes fewer.
/// roc-star's own generators read a length after what it counts.
const Prefixed = struct {
    const most = 16;
    const places = 4;

    fn count(n: usize) usize {
        return n *| (most * places * 2);
    }

    fn make(index: usize, payload: []const u8, out: []u8) ?usize {
        const n = payload.len;
        const at = index % n;
        const choice = index / n;
        const size = choice / (places * 2) + 1;
        const lower: u8 = if (choice % 2 == 0) @intCast(size) else 1;
        if ((choice % 2 == 1 and size == 1) or payload[at] < lower or size >= n) return null;
        const start = switch (choice / 2 % places) {
            0 => at + 1,
            1 => if (at < size) return null else at - size,
            2 => 0,
            else => n - size,
        };
        if (start + size > n or (start <= at and at < start + size)) return null;
        // The ends of the input are often next to the byte as well.
        if (choice / 2 % places >= 2 and (start == at + 1 or start + size == at)) return null;
        const length = remove(payload, out, start, size).?;
        out[if (at < start) at else at - size] -= lower;
        return length;
    }
};

/// Remove two blocks, from an input that is small enough to try every pair.
const Pairs = struct {
    const most = 10_000;

    fn widths(n: usize) usize {
        for ([_]usize{ 4, 2, 1 }) |width| if (width * width *| n *| n <= most) return width;
        return 0;
    }

    fn count(n: usize) usize {
        const width = widths(n);
        return width * width * n * n;
    }

    fn make(index: usize, payload: []const u8, out: []u8) ?usize {
        const n = payload.len;
        const width = widths(n);
        const second = index % n;
        const first = index / n % n;
        const pair = index / (n * n);
        const first_size = @as(usize, 1) << @intCast(pair % width);
        const second_size = @as(usize, 1) << @intCast(pair / width);
        // Two that touch are one block.
        if (second <= first + first_size or second + second_size > n) return null;
        @memcpy(out[0..first], payload[0..first]);
        const middle = payload[first + first_size .. second];
        @memcpy(out[first..][0..middle.len], middle);
        const rest = payload[second + second_size ..];
        @memcpy(out[first + middle.len ..][0..rest.len], rest);
        return first + middle.len + rest.len;
    }
};

/// Remove up to four bytes and give one other byte any value. Joining two lists
/// needs this: the bytes between them go, and the length of one grows.
const Exchanged = struct {
    const most = 300_000;
    const sizes = 4;
    const values = 256;

    /// The bytes nearest before the removal come first, then those behind it.
    fn all(n: usize) usize {
        return if (n < 2) 0 else 2 * (n - 1) *| (n * sizes * values);
    }

    fn count(n: usize) usize {
        return @min(all(n), most);
    }

    fn make(index: usize, payload: []const u8, out: []u8) ?usize {
        const n = payload.len;
        const value: u8 = @intCast(index % values);
        const size = index / values % sizes + 1;
        const at = index / (values * sizes) % n;
        const place = index / (values * sizes * n);
        if (at + size > n) return null;
        const changed = if (place < n - 1)
            (if (place + 1 > at) return null else at - (place + 1))
        else
            at + size + (place - (n - 1));
        // Its own value is a removal alone, which is tried before.
        if (changed >= n or payload[changed] == value) return null;
        const length = remove(payload, out, at, size).?;
        out[if (changed < at) changed else changed - size] = value;
        return length;
    }
};

/// Whether the lists leave out some changes, because this input is too long to
/// try all of them.
pub fn leavesOut(input: []const u8) bool {
    const n = input.len - frameLength(input);
    return Exchanged.all(n) > Exchanged.most or Pairs.widths(n) == 0 or n > Anywhere.small;
}

fn remove(payload: []const u8, out: []u8, at: usize, size: usize) ?usize {
    @memcpy(out[0..at], payload[0..at]);
    const rest = payload[at + size ..];
    @memcpy(out[at..][0..rest.len], rest);
    return at + rest.len;
}

/// How many places the lists have for an input of this length.
fn listed(n: usize) usize {
    var total: usize = 0;
    for (lists) |list| total += list.count(n);
    return total;
}

/// Ten times the single removals: random changes find little that the lists do
/// not have, so a slow target should not wait long for them.
fn randomTries(n: usize) usize {
    return @min(100_000, 10 * (Aligned.count(n) + Anywhere.count(n)));
}

/// How many candidates there are for `input`, from 0 to one below this.
pub fn placeCount(input: []const u8) usize {
    const n = input.len - frameLength(input);
    return listed(n) + randomTries(n);
}

/// Whether a place is one of the random changes, which come last.
fn isRandom(input: []const u8, index: usize) bool {
    return index >= listed(input.len - frameLength(input));
}

/// The candidate at `index`, in `out`. `start` is the place in the lists where
/// this pass began; it goes round to the places before it.
pub fn candidate(input: []const u8, start: usize, index: usize, out: []u8) ?[]const u8 {
    const frame = frameLength(input);
    const payload = input[frame..];
    @memcpy(out[0..frame], input[0..frame]);
    const places = listed(payload.len);
    const length = found: {
        if (index >= places) break :found randomChange(index - places, payload, out[frame..]);
        var left = (start + index) % places;
        for (lists) |list| {
            const here = list.count(payload.len);
            if (left < here) break :found list.make(left, payload, out[frame..]);
            left -= here;
        }
        unreachable;
    } orelse return null;
    const made = out[0 .. frame + length];
    // libFuzzer never tries an empty input, so it is no result either.
    return if (made.len != 0 and better(made, input)) made else null;
}

/// Where the next pass begins, once the candidate at `index` was accepted.
pub fn continueAt(input: []const u8, start: usize, index: usize, accepted: []const u8) usize {
    const n = input.len - frameLength(input);
    if (index >= listed(n)) return 0;
    const place = (start + index) % listed(n);
    if (place >= Aligned.count(n)) return 0;
    return Aligned.after(Aligned.find(place, n), accepted.len - frameLength(accepted));
}

/// One to four changes, of which one makes the input shorter. The same place
/// always gives the same candidate.
fn randomChange(place: usize, payload: []const u8, out: []u8) ?usize {
    if (payload.len == 0) return null;
    var generator = std.Random.DefaultPrng.init(0x726f_632d_7374_6172 +% place);
    const random = generator.random();
    @memcpy(out[0..payload.len], payload);
    var n = payload.len;
    const size = random.intRangeAtMost(usize, 1, @as(usize, 1) << @intCast(random.uintAtMost(u6, std.math.log2_int(usize, n))));
    const at = random.uintAtMost(usize, n - size);
    std.mem.copyForwards(u8, out[at..], out[at + size .. n]);
    n -= size;
    if (n == 0) return null;
    for (0..random.uintAtMost(usize, 3)) |_| {
        const target = random.uintLessThan(usize, n);
        switch (random.uintLessThan(u8, 6)) {
            0 => out[target] = random.int(u8),
            1 => out[target] = random.uintAtMost(u8, 8),
            2 => out[target] -= random.uintAtMost(u8, out[target]),
            3 => out[target] = out[random.uintLessThan(usize, n)],
            4 => std.mem.swap(u8, &out[target], &out[random.uintLessThan(usize, n)]),
            else => if (n > 1) {
                std.mem.copyForwards(u8, out[target .. n - 1], out[target + 1 .. n]);
                n -= 1;
            },
        }
    }
    return n;
}

/// What the supervisor asks of a worker, and what the worker has done.
pub const Shared = extern struct {
    /// Where the lists begin in this pass, and how far it is.
    start: u64 = 0,
    index: u64 = 0,
    /// How long this worker may search, and how many more inputs it may run.
    left_ms: u64 = 0,
    left_runs: u64 = 0,
    /// Set while a candidate runs. One that ends the process leaves it set.
    running: u64 = 0,
    /// The candidates of this pass that ran, and all that ran.
    changes: u64 = 0,
    random: u64 = 0,
    runs: u64 = 0,
    ended: u64 = 0,
    /// Hashes of inputs that were judged in a process of their own and are no
    /// result, so that a later candidate with the same bytes is not run again.
    judged_count: u64 = 0,
    judged: [496]u64 = @splat(0),

    pub const Ended = enum(u64) { no, whole_pass, time, runs, _ };

    pub fn how(self: *const Shared) Ended {
        return @fromBackingInt(self.ended);
    }

    /// Begin a pass over another input.
    pub fn restart(self: *Shared, start: usize) void {
        self.start = start;
        self.index = 0;
        self.changes = 0;
        self.random = 0;
    }

    /// Go on after a candidate that is no result. `judged` has its bytes,
    /// unless nothing is known about it: then the same bytes are tried again.
    pub fn skip(self: *Shared, judged: ?[]const u8) void {
        self.index += 1;
        const bytes = judged orelse return;
        if (self.judged_count == self.judged.len) return;
        self.judged[@intCast(self.judged_count)] = std.hash.Wyhash.hash(0, bytes);
        self.judged_count += 1;
    }

    fn wasJudged(self: *const Shared, bytes: []const u8) bool {
        if (self.judged_count == 0) return false;
        return std.mem.indexOfScalar(u64, self.judged[0..@intCast(self.judged_count)], std.hash.Wyhash.hash(0, bytes)) != null;
    }
};

/// Map the file at `path`, and make it first in the supervisor.
pub fn share(allocator: std.mem.Allocator, path: []const u8, create: bool) !*Shared {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const file = native.fopen(path_z.ptr, if (create) "w+b" else "r+b") orelse return error.CannotOpenSharedSearch;
    defer _ = std.c.fclose(file);
    if (create) {
        // A write to a mapping without room on the disk would end the process.
        const empty: Shared = .{};
        if (std.c.fwrite(@ptrCast(&empty), 1, @sizeOf(Shared), file) != @sizeOf(Shared) or native.fflush(file) != 0) return error.CannotSizeSharedSearch;
    }
    if (native.windows) return @ptrCast(@alignCast(native.star_map(native.fileno(file), @sizeOf(Shared)) orelse return error.CannotMapSharedSearch));
    const view = std.c.mmap(null, @sizeOf(Shared), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, native.fileno(file), 0);
    if (view == std.c.MAP_FAILED) return error.CannotMapSharedSearch;
    return @ptrCast(@alignCast(view));
}

pub fn unmap(shared: *Shared) void {
    if (native.windows) native.star_unmap(shared) else _ = std.c.munmap(@ptrCast(@alignCast(shared)), @sizeOf(Shared));
}

/// The argument with which the supervisor starts a worker of the search.
pub const argument = "-star_minimize=";

/// The search that this process works on.
var assigned: ?*Shared = null;

pub fn assign(path: []const u8) !void {
    assigned = try share(std.heap.c_allocator, path, false);
}

/// In a worker, whose first input is the current one: run its candidates.
/// False when this process is no such worker.
pub fn work(input: []const u8, run: *const fn ([]const u8) void) bool {
    const shared = assigned orelse return false;
    assigned = null;
    const out = std.heap.c_allocator.alloc(u8, input.len) catch return true;
    defer std.heap.c_allocator.free(out);
    // libFuzzer checks that its own copy is not changed.
    search(shared, input, out, run);
    return true;
}

fn search(shared: *Shared, input: []const u8, out: []u8, run: *const fn ([]const u8) void) void {
    const started = native.nowNs();
    const places = placeCount(input);
    while (shared.index < places) : (shared.index += 1) {
        if ((native.nowNs() - started) / std.time.ns_per_ms >= shared.left_ms) return end(shared, .time);
        const index: usize = @intCast(shared.index);
        const made = candidate(input, @intCast(shared.start), index, out) orelse continue;
        if (shared.wasJudged(made)) continue;
        if (shared.left_runs == 0) return end(shared, .runs);
        shared.left_runs -= 1;
        shared.runs += 1;
        if (isRandom(input, index)) shared.random += 1 else shared.changes += 1;
        @atomicStore(u64, &shared.running, 1, .release);
        run(made);
        @atomicStore(u64, &shared.running, 0, .release);
    }
    end(shared, .whole_pass);
}

fn end(shared: *Shared, how: Shared.Ended) void {
    shared.ended = @backingInt(how);
}

fn expectCandidate(input: []const u8, wanted: []const u8) !void {
    var out: [512]u8 = undefined;
    for (0..listed(input.len - frameLength(input))) |index| {
        if (candidate(input, 0, index, &out)) |made| if (std.mem.eql(u8, made, wanted)) return;
    }
    std.debug.print("no candidate {any} of {any}\n", .{ wanted, input });
    return error.NoSuchCandidate;
}

test "the lists have every single removal, a length with its data, and pairs of removals" {
    // One block of any size from anywhere.
    const letters = "abcdefghijk";
    for (1..letters.len) |size| for (0..letters.len - size + 1) |at| {
        var wanted: [letters.len]u8 = undefined;
        const length = remove(letters, &wanted, at, size).?;
        try expectCandidate(letters, wanted[0..length]);
    };
    // Three lower and three bytes fewer, on either side of the length.
    try expectCandidate(&.{ 9, 5, 1, 2, 3, 4, 5, 9 }, &.{ 9, 2, 4, 5, 9 });
    try expectCandidate(&.{ 9, 1, 2, 3, 4, 5, 5, 9 }, &.{ 9, 1, 2, 2, 9 });
    // One item of three bytes fewer.
    try expectCandidate(&.{ 9, 2, 1, 1, 1, 2, 2, 2, 9 }, &.{ 9, 1, 2, 2, 2, 9 });
    // Two bytes that are not next to each other.
    try expectCandidate("a1b2c", "abc");
    // Two lists of two and three become one of five: no byte is lower.
    try expectCandidate(&.{ 2, 7, 7, 3, 8, 8, 8 }, &.{ 5, 7, 7, 8, 8, 8 });
    // The byte may also come after what is removed.
    try expectCandidate(&.{ 7, 7, 3, 8, 8, 8, 2 }, &.{ 7, 7, 8, 8, 8, 5 });
    try std.testing.expect(!leavesOut("twelve bytes") and leavesOut("thirteen more"));
}

test "every candidate is shorter, keeps the frame and is the same each time" {
    var one: [512]u8 = undefined;
    var two: [512]u8 = undefined;
    var bytes: [300]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i *% 37);
    var framed = bytes;
    @memcpy(framed[0..5], "RFZ\x01\x00");
    for ([_][]const u8{ "a", "ab", bytes[0..30], &bytes, framed[0..5], framed[0..6], framed[0..40] }) |input| {
        const frame = frameLength(input);
        for (0..placeCount(input)) |index| {
            const made = candidate(input, 7, index, &one) orelse continue;
            try std.testing.expect(made.len != 0 and made.len < input.len and made.len >= frame);
            try std.testing.expectEqualStrings(input[0..frame], made[0..frame]);
            try std.testing.expectEqualStrings(made, candidate(input, 7, index, &two).?);
        }
    }
    // One byte has no smaller form.
    for (0..placeCount("a")) |index| try std.testing.expect(candidate("a", 0, index, &one) == null);
}

test "random changes are bounded by the length of the input" {
    try std.testing.expectEqual(@as(usize, 100_000), randomTries(100_000));
    try std.testing.expect(randomTries(3) < 200);
    try std.testing.expect(randomTries(3) < randomTries(30));
}

test "a pass that goes on in the middle of the lists still tries all of them" {
    const State = struct {
        var seen: usize = 0;
        fn count(_: []const u8) void {
            seen += 1;
        }
    };
    const input = "length and data";
    var out: [32]u8 = undefined;
    var shared: Shared = .{ .left_ms = 60_000, .left_runs = std.math.maxInt(u64) };
    search(&shared, input, &out, &State.count);
    try std.testing.expectEqual(Shared.Ended.whole_pass, shared.how());
    const all = State.seen;
    try std.testing.expectEqual(all, shared.changes + shared.random);
    for ([_]usize{ 1, 40, listed(input.len) - 1 }) |start| {
        State.seen = 0;
        shared.restart(start);
        search(&shared, input, &out, &State.count);
        try std.testing.expectEqual(all, State.seen);
    }
    // One that was judged on its own does not run again, whatever makes it.
    State.seen = 0;
    shared.restart(0);
    shared.skip("length and dat");
    shared.index = 0;
    search(&shared, input, &out, &State.count);
    try std.testing.expect(State.seen < all);
    // A limit is no whole pass.
    shared.restart(0);
    shared.left_runs = 3;
    search(&shared, input, &out, &State.count);
    try std.testing.expectEqual(Shared.Ended.runs, shared.how());
    shared.left_ms = 0;
    search(&shared, input, &out, &State.count);
    try std.testing.expectEqual(Shared.Ended.time, shared.how());
}

test "the search goes on where it removed something" {
    // 16 bytes, blocks of 4: the third of them was removed.
    const before = "aaaabbbbccccdddd";
    var out: [16]u8 = undefined;
    const index = 1 + 2 + 2;
    const after = candidate(before, 0, index, &out).?;
    try std.testing.expectEqualStrings("aaaabbbbdddd", after);
    var next: [16]u8 = undefined;
    try std.testing.expectEqualStrings("aaaabbbb", candidate(after, continueAt(before, 0, index, after), 0, &next).?);
    try std.testing.expectEqual(@as(usize, 0), continueAt(before, 0, placeCount(before) - 1, after));
}
