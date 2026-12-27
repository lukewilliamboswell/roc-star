//! The declared `max_growth` of a benchmark, and whether a fitted growth keeps
//! it. A limit is kept, or exceeded, only beyond doubt; anything else is not
//! judged.

const std = @import("std");
const stats = @import("bench_stats.zig");

/// The shapes a `max_growth` names, slowest first.
pub const Shape = enum {
    constant,
    logarithmic,
    linear,
    n_log_n,
    quadratic,
    cubic,
    power,
    exponential,

    pub fn roc(s: Shape) []const u8 {
        return switch (s) {
            .constant => "Constant",
            .logarithmic => "Logarithmic",
            .linear => "Linear",
            .n_log_n => "NLogN",
            .quadratic => "Quadratic",
            .cubic => "Cubic",
            .power => "Power",
            .exponential => "Exponential",
        };
    }
};

/// A declared `max_growth`.
pub const Ceiling = struct {
    shape: Shape,
    /// The k of `Power(k)`.
    power: f64 = 0,

    pub fn words(c: Ceiling, arena: std.mem.Allocator) []const u8 {
        if (c.shape == .power) return std.fmt.allocPrint(arena, "Power({d})", .{c.power}) catch "Power";
        return c.shape.roc();
    }
};

/// How far up the shapes a growth class is, on the scale of `Shape`.
fn classRank(c: stats.Class) f64 {
    return switch (c) {
        .irregular, .constant => 0,
        .logarithmic => 1,
        .sub_linear => 1.5,
        .linear => 2,
        .n_log_n => 3,
        .super_linear => 3.5,
        .quadratic => 4,
        .cubic => 5,
        .exponential_or_worse => 6,
        .exponential => 7,
    };
}

pub fn shapeRank(s: Shape) f64 {
    return switch (s) {
        .constant => 0,
        .logarithmic => 1,
        .linear => 2,
        .n_log_n => 3,
        .quadratic => 4,
        .cubic => 5,
        .power => 3.5,
        .exponential => 7,
    };
}

/// The largest exponent of n a ceiling allows the growing part.
fn ceilingPower(c: Ceiling) f64 {
    return switch (c.shape) {
        .constant => 0,
        .logarithmic => 0.15,
        .linear => 1.05,
        .n_log_n => 1.3,
        .quadratic => 2.1,
        .cubic => 3.1,
        .power => c.power + 0.05,
        .exponential => std.math.inf(f64),
    };
}

/// Whether growth `g` is beyond doubt faster than ceiling `c`: its slowest
/// plausible shape is above the ceiling and, for a polynomial ceiling, its
/// lowest plausible exponent too.
fn overCeiling(g: stats.Growth, c: Ceiling) bool {
    if (c.shape == .exponential) return false;
    if (g.low == .exponential or (g.low == .exponential_or_worse and g.power_low > 4)) return true;
    if (c.shape == .power) {
        return g.low != .constant and g.low != .logarithmic and g.power_low > ceilingPower(c);
    }
    if (classRank(g.low) <= shapeRank(c.shape)) return false;
    if (c.shape == .constant or c.shape == .logarithmic) return true;
    return g.power_low > ceilingPower(c);
}

/// Whether growth `g` stays within ceiling `c` in every way the measurements
/// allow. Growth that is neither this nor over is not judged: noisy sizes
/// must not read as a kept limit.
fn withinCeiling(g: stats.Growth, c: Ceiling) bool {
    if (c.shape == .exponential) return true;
    if (g.low == .irregular or g.high == .irregular or overCeiling(g, c)) return false;
    if (classRank(g.high) <= shapeRank(c.shape) and c.shape != .power) return true;
    return switch (g.high) {
        .exponential, .exponential_or_worse => false,
        else => g.power_high <= ceilingPower(c),
    };
}

/// The measurements of a cost in time, which a verdict on time also reads.
pub const Times = struct { sizes: []const f64, costs: []const f64 };

pub const Verdict = enum {
    within,
    over,
    /// Over by the fit, on too few sizes to say so of time.
    few_sizes,
    unsettled,
};

/// A time fails a limit only when it grows by at least this power of n faster:
/// `Linear` and `NLogN` from n^1.5 on. Time grows faster than the work for
/// reasons that are not in the code. A list that outgrows a processor cache
/// takes up to twice as long per element, on every run, and linear code then
/// fits an exponent of up to 1.4. So a time never tells n from n log n; a
/// count does. In 828 recorded sweeps of linear and n log n code and of
/// quadratic code, put together in rounds as `bench` does, none of the first
/// two were over, and 98% to 100% of the sweeps of each quadratic program.
const time_power = 0.5;

/// A time needs one size more than a fit does. The fit has three parameters (a
/// fixed cost, a factor and an exponent), so four sizes leave little to
/// contradict it. Of the recorded sweeps of linear code, reduced to four sizes,
/// a few come out over a linear limit; with five sizes none does.
pub const time_sizes = 5;

/// The exponent a time must be above to fail limit `c`.
fn timePower(c: Ceiling) f64 {
    return time_power + switch (c.shape) {
        .constant, .logarithmic => 0,
        .linear, .n_log_n => 1,
        .quadratic => 2,
        .cubic => 3,
        .power => c.power,
        .exponential => std.math.inf(f64),
    };
}

/// Whether growth `g` keeps limit `c`. `times` holds the measurements when `g`
/// is of time, and is null for a count, which repeats from run to run.
pub fn judge(g: stats.Growth, c: Ceiling, times: ?Times) Verdict {
    if (withinCeiling(g, c)) return .within;
    if (!overCeiling(g, c)) return .unsettled;
    const t = times orelse return .over;
    if (g.power_low <= timePower(c)) return .unsettled;
    var points: usize = 0;
    for (t.sizes, t.costs) |size, cost| points += @intFromBool(size > 1 and cost > 0);
    return if (points < time_sizes) .few_sizes else .over;
}

/// The slowest growth that the measurements rule out, as an exponent of n: at
/// the measured sizes the cost grows slower than this. Null when they rule
/// nothing out. It comes from the ranges that `judge` reads, and is no verdict.
///
/// A cost with a linear and a small quadratic part fits a power below its
/// growth at the largest sizes, so the slope there counts too.
pub fn ruledOut(g: stats.Growth) ?f64 {
    if (g.step_to > 0 or g.low == .irregular) return null;
    const shape: f64 = switch (g.high) {
        .constant => 0,
        .logarithmic => 0.15,
        .sub_linear, .super_linear => g.power_high,
        .linear => 1.05,
        .n_log_n => 1.2,
        .quadratic => 2,
        .cubic => 3,
        .irregular, .exponential_or_worse, .exponential => return null,
    };
    const most = @max(shape, g.power_high, g.top_high);
    // The fit tries no larger power, so nothing above it was ruled out.
    if (most >= stats.max_power - 0.01) return null;
    // The next tenth above everything that fits.
    return (@floor(most * 10 + 1e-6) + 1) / 10;
}

/// How the declared limits of several workloads ended.
pub const Tally = struct {
    declared: usize = 0,
    kept: usize = 0,
    exceeded: usize = 0,
    /// Of those not judged, how many have a growth that was ruled out, and the
    /// largest exponent of theirs.
    ruled_out: usize = 0,
    ruled_out_from: f64 = 0,

    pub fn add(t: *Tally, judged: bool, over: bool, ruled_out: ?f64) void {
        t.declared += 1;
        if (over) t.exceeded += 1 else if (judged) t.kept += 1 else if (ruled_out) |power| {
            t.ruled_out += 1;
            t.ruled_out_from = @max(t.ruled_out_from, power);
        }
    }

    pub fn words(t: Tally, arena: std.mem.Allocator) ![]const u8 {
        const unjudged = t.declared - t.kept - t.exceeded;
        const line = try std.fmt.allocPrint(arena, "max_growth: of {d} declared limit{s}, {d} kept, {d} exceeded, {d} NOT JUDGED", .{ t.declared, if (t.declared == 1) "" else "s", t.kept, t.exceeded, unjudged });
        if (t.ruled_out == 0) return line;
        return std.fmt.allocPrint(arena, "{s}, of which {d} with growth of n^{d:.1} or more ruled out", .{ line, t.ruled_out, t.ruled_out_from });
    }
};

test "growth is ruled out only above everything that fits" {
    const base: stats.Growth = .{ .exponent = 1, .r2 = 1, .points = 5, .fixed = 0, .scale = 1, .shape = .linear, .power = 1, .power_low = 0.98, .power_high = 1.02, .low = .linear, .high = .linear, .class = .linear, .max_size = 8000, .fixed_share = 0 };
    for ([_]struct { stats.Class, f64, f64, ?f64 }{
        .{ .linear, 1.02, 1.02, 1.1 },
        .{ .n_log_n, 1.05, 1.1, 1.3 },
        .{ .n_log_n, 1.27, 1.1, 1.3 },
        .{ .n_log_n, 1.3, 1.1, 1.4 },
        .{ .n_log_n, 1.27, 1.52, 1.6 },
        .{ .quadratic, 1.9, 1.9, 2.1 },
        .{ .cubic, 4, 2, null },
        .{ .exponential, 2, 2, null },
        .{ .irregular, 2, 2, null },
    }) |case| {
        var g = base;
        g.high, g.power_high, g.top_high, const expected = case;
        const actual = ruledOut(g);
        try std.testing.expectEqual(expected == null, actual == null);
        if (expected) |power| try std.testing.expectApproxEqAbs(power, actual.?, 1e-9);
    }
    var step = base;
    step.step_to = 2000;
    try std.testing.expectEqual(null, ruledOut(step));
}

test "limits are counted apart, and what was ruled out is not a pass" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var t: Tally = .{};
    t.add(true, false, null);
    t.add(true, true, null);
    t.add(false, false, null);
    try std.testing.expectEqualStrings("max_growth: of 3 declared limits, 1 kept, 1 exceeded, 1 NOT JUDGED", try t.words(arena.allocator()));
    t.add(false, false, 1.3);
    t.add(false, false, 2.1);
    try std.testing.expectEqualStrings("max_growth: of 5 declared limits, 1 kept, 1 exceeded, 3 NOT JUDGED, of which 2 with growth of n^2.1 or more ruled out", try t.words(arena.allocator()));
}

test "a growth limit is kept only when every plausible growth keeps it" {
    const growth = struct {
        fn of(low: stats.Class, high: stats.Class, power_low: f64, power_high: f64) stats.Growth {
            return .{ .exponent = power_low, .r2 = 1, .points = 5, .fixed = 0, .scale = 1, .shape = low, .power = (power_low + power_high) / 2, .power_low = power_low, .power_high = power_high, .low = low, .high = high, .class = low, .max_size = 8000, .fixed_share = 0 };
        }
    }.of;
    const n_log_n: Ceiling = .{ .shape = .n_log_n };
    const linear: Ceiling = .{ .shape = .linear };
    const power: Ceiling = .{ .shape = .power, .power = 1.5 };
    for ([_]struct { stats.Growth, Ceiling, Verdict }{
        // A quadratic cost measured on a busy machine.
        .{ growth(.n_log_n, .cubic, 1.1, 2.9), n_log_n, .unsettled },
        .{ growth(.quadratic, .quadratic, 1.95, 2.05), n_log_n, .over },
        .{ growth(.linear, .n_log_n, 0.98, 1.2), n_log_n, .within },
        .{ growth(.linear, .linear, 0.98, 1.02), linear, .within },
        .{ growth(.linear, .n_log_n, 0.98, 1.2), linear, .unsettled },
        .{ growth(.linear, .n_log_n, 0.98, 1.04), linear, .within },
        .{ growth(.linear, .linear, 0.98, 1.02), power, .within },
        .{ growth(.linear, .quadratic, 1, 2), power, .unsettled },
        .{ growth(.quadratic, .quadratic, 1.95, 2.05), power, .over },
        .{ growth(.linear, .exponential, 1, 1.2), linear, .unsettled },
        .{ growth(.cubic, .exponential, 3, 9), .{ .shape = .exponential }, .within },
    }) |case| {
        const g, const ceiling, const expected = case;
        const actual: Verdict = judge(g, ceiling, null);
        try std.testing.expectEqual(expected, actual);
    }
}

/// Median times (ns) of linear code, each row one round, recorded on a shared
/// Windows machine with a 100 ns clock: a fold, `List.map` and `U64.to_str`
/// over a list. The sizes double from `first`.
const recorded = [_]struct { first: f64, programs: usize = 1, times: []const []const f64 }{
    .{ .first = 10000, .programs = 2, .times = &.{
        &.{ 500, 900, 1600, 3200, 7900 },
        &.{ 700, 1500, 2400, 7700, 18500 },
        &.{ 500, 800, 1600, 3000, 8100 },
        &.{ 700, 1500, 2400, 7700, 17700 },
        &.{ 500, 800, 1500, 3000, 7700 },
        &.{ 700, 1500, 2500, 7400, 17200 },
        &.{ 500, 800, 1500, 2900, 7700 },
        &.{ 700, 1700, 2400, 7600, 17400 },
        &.{ 500, 800, 1600, 3000, 7900 },
        &.{ 700, 1500, 3000, 7800, 18300 },
        &.{ 500, 800, 1600, 3000, 8100 },
        &.{ 700, 1500, 2400, 7900, 27600 },
    } },
    .{ .first = 10000, .times = &.{
        &.{ 700, 1700, 2500 },
        &.{ 700, 1500, 2900 },
        &.{ 700, 1500, 2400 },
        &.{ 800, 1500, 3700 },
        &.{ 700, 1500, 3000 },
        &.{ 700, 1500, 2400 },
    } },
    .{ .first = 1000, .times = &.{
        &.{ 7100, 14100, 28600, 56700, 114100 },
        &.{ 7000, 15000, 27800, 55000, 111700 },
        &.{ 6900, 13900, 29100, 54800, 110600 },
        &.{ 8800, 16700, 29700, 58000, 117800 },
        &.{ 7100, 14200, 28300, 56600, 115200 },
        &.{ 7000, 14100, 28000, 56600, 112600 },
    } },
    .{ .first = 100000, .programs = 2, .times = &.{
        &.{ 3700, 10200, 22100, 46100, 108100 },
        &.{ 10300, 22700, 47200, 97300, 269650 },
        &.{ 3800, 10300, 22300, 47200, 97700 },
        &.{ 11700, 51700, 50700, 114100, 329900 },
        &.{ 4800, 11000, 23000, 47100, 126800 },
        &.{ 11600, 24800, 59900, 103900, 279650 },
        &.{ 3900, 10300, 21900, 45600, 92500 },
        &.{ 9900, 22300, 60300, 107600, 319300 },
        &.{ 4100, 12300, 26800, 50800, 119700 },
        &.{ 12600, 27600, 54600, 139700, 433900 },
    } },
    .{ .first = 16000, .times = &.{
        &.{ 118300, 235700, 461100, 1003150 },
        &.{ 115600, 256100, 524700, 1059000 },
        &.{ 117900, 241400, 489100, 994950 },
        &.{ 125400, 255300, 528100, 1065200 },
        &.{ 132700, 275900, 574100, 1122950 },
    } },
};

/// Judge doubling sizes from `first` as `bench` does, each row of `rounds`
/// with the times of one round.
fn judgeRounds(first: f64, rounds: []const []const f64, limit: Ceiling) Verdict {
    return judgedRounds(first, rounds, limit).verdict;
}

fn judgedRounds(first: f64, rounds: []const []const f64, limit: Ceiling) struct { verdict: Verdict = .unsettled, ruled_out: ?f64 = null } {
    const count = rounds[0].len;
    var sizes: [8]f64 = undefined;
    var costs: [8]f64 = undefined;
    var noise: [8]f64 = undefined;
    var by_size: [8][8]f64 = undefined;
    var cases: [8][]f64 = undefined;
    var estimates: [8]stats.Estimate = undefined;
    for (0..count) |i| {
        sizes[i] = first * std.math.pow(f64, 2, @floatFromInt(i));
        for (rounds, 0..) |times, k| by_size[i][k] = times[i];
        cases[i] = by_size[i][0..rounds.len];
    }
    stats.fromRounds(cases[0..count], estimates[0..count]);
    for (estimates[0..count], 0..) |e, i| {
        costs[i] = e.value;
        noise[i] = e.err + stats.time_noise + 50 / e.value;
    }
    const g = stats.fitWithNoise(sizes[0..count], costs[0..count], noise[0..count]) orelse return .{};
    if (g.step_to > 0 or g.low == .irregular) return .{};
    return .{ .verdict = judge(g, limit, .{ .sizes = sizes[0..count], .costs = costs[0..count] }), .ruled_out = ruledOut(g) };
}

test "no recorded time of linear code is over a linear limit" {
    var sweeps: usize = 0;
    for (recorded) |set| for (0..set.programs) |program| {
        // Every choice of all rounds of a program but one.
        for (0..set.times.len / set.programs) |without| {
            var rounds: [8][]const f64 = undefined;
            var n: usize = 0;
            for (set.times, 0..) |times, row| {
                if (row % set.programs != program or row / set.programs == without) continue;
                rounds[n] = times;
                n += 1;
            }
            sweeps += 1;
            try std.testing.expect(judgeRounds(set.first, rounds[0..n], .{ .shape = .linear }) != .over);
            try std.testing.expect(judgeRounds(set.first, rounds[0..n], .{ .shape = .n_log_n }) != .over);
        }
    };
    try std.testing.expectEqual(39, sweeps);
}

test "a limit on time never fails linear code and always fails quadratic code" {
    var prng = std.Random.DefaultPrng.init(12);
    const random = prng.random();
    const Cost = enum { linear, cache_edge, n_1_5, quadratic };
    const sweeps = 200;
    // Sizes from 1000.
    for ([_]usize{ 4, 5, 7 }) |count| for (std.enums.values(Cost)) |cost| {
        var over_linear: usize = 0;
        var over_n_log_n: usize = 0;
        var within_linear: usize = 0;
        for (0..sweeps) |_| {
            // Where the data outgrows a cache and an element costs twice as
            // much, in every round.
            const edge = random.float(f64) * @as(f64, @floatFromInt(count - 1));
            var times: [5][7]f64 = undefined;
            var rounds: [5][]const f64 = undefined;
            for (&times, &rounds) |*row, *round| {
                for (row[0..count], 0..) |*t, i| {
                    const doublings: f64 = @floatFromInt(i);
                    const n = 1000 * std.math.pow(f64, 2, doublings);
                    const exact = switch (cost) {
                        .linear => 100 * n,
                        .cache_edge => 100 * n * (1 + 1 / (1 + @exp(-3 * (doublings - edge)))),
                        .n_1_5 => 20 * std.math.pow(f64, n, 1.5),
                        .quadratic => n * n,
                    };
                    // Processes differ by 7%.
                    t.* = exact * @exp(0.07 * random.floatNorm(f64));
                }
                round.* = row[0..count];
            }
            const linear = judgeRounds(1000, &rounds, .{ .shape = .linear });
            over_linear += @intFromBool(linear == .over);
            within_linear += @intFromBool(linear == .within);
            over_n_log_n += @intFromBool(judgeRounds(1000, &rounds, .{ .shape = .n_log_n }) == .over);
        }
        switch (cost) {
            .linear, .cache_edge => try std.testing.expectEqual(0, over_linear + over_n_log_n),
            // The price of `time_power`: it is not found, and not kept either.
            .n_1_5 => try std.testing.expectEqual(0, within_linear),
            .quadratic => {
                const found: usize = if (count >= time_sizes) sweeps else 0;
                try std.testing.expectEqual(0, within_linear);
                try std.testing.expectEqual(found, over_linear);
                try std.testing.expectEqual(found, over_n_log_n);
            },
        }
    };
}

test "growth that a time rules out is not the growth it has" {
    var prng = std.Random.DefaultPrng.init(21);
    const random = prng.random();
    const sweeps = 200;
    var wrong: usize = 0;
    var bounded: usize = 0;
    for ([_]usize{ 4, 5, 7 }) |count| for ([_]f64{ 0.03, 0.07, 0.15 }) |spread| {
        // Linear code with a quadratic part that is this many times the linear
        // one at the largest size, and at last a cost that is only quadratic.
        for ([_]f64{ 0, 0.3, 1, 3, 10, std.math.inf(f64) }) |part| for (0..sweeps) |_| {
            var times: [5][7]f64 = undefined;
            var rounds: [5][]const f64 = undefined;
            for (&times, &rounds) |*row, *round| {
                for (row[0..count], 0..) |*t, i| {
                    const share = std.math.pow(f64, 2, @as(f64, @floatFromInt(i)) - @as(f64, @floatFromInt(count - 1)));
                    const exact = if (std.math.isInf(part)) share * share else share * (1 + part * share);
                    t.* = 1e8 * exact * @exp(spread * random.floatNorm(f64));
                }
                round.* = row[0..count];
            }
            const power = judgedRounds(1000, &rounds, .{ .shape = .linear }).ruled_out orelse continue;
            // Its growth between the two largest sizes.
            const growth = if (std.math.isInf(part)) 2 else 1 + @log2((1 + part) / (1 + part / 2));
            bounded += 1;
            wrong += @intFromBool(power <= growth);
        };
    };
    try std.testing.expect(bounded > 9_000);
    // One in a thousand is clearly rare. Without the slope at the largest
    // sizes it is one in twelve.
    try std.testing.expect(wrong * 1000 <= bounded);
}

test "too few sizes are named only when a time is otherwise over its limit" {
    try std.testing.expectEqual(.few_sizes, judgeRounds(1000, &.{ &.{ 1e6, 4e6, 16e6, 64e6 }, &.{ 1e6, 4e6, 16e6, 64e6 } }, .{ .shape = .linear }));
    try std.testing.expectEqual(.unsettled, judgeRounds(1000, &.{ &.{ 1e5, 2e5, 4e5 }, &.{ 1e5, 2e5, 4e5 } }, .{ .shape = .linear }));
}

test "a time that a change of the machine's speed raised is not over its limit" {
    // Time for each of 256 to 8192 items of linear code, as recorded with
    // each size measured once, one after another.
    const per_item = [_]f64{ 312, 296, 320, 458, 412, 438 };
    var times: [per_item.len]f64 = undefined;
    for (&times, per_item, 0..) |*t, cost, i| t.* = cost * 256 * std.math.pow(f64, 2, @floatFromInt(i));
    try std.testing.expect(judgeRounds(256, &.{ &times, &times }, .{ .shape = .linear }) != .over);
}
