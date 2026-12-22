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

/// How far above the limit's exponent the lowest plausible exponent of a time
/// must lie. A list that outgrows a processor cache takes up to twice as long
/// per element, on every run: linear code then fits an exponent up to 0.3
/// above 1. With this margin and the two rules below, none of 39 recorded
/// series of linear code read as over its limit (7 did without them, and 1
/// with the margin alone), while quadratic code still does. The price: n^1.5
/// is not found over `NLogN` on time.
const time_margin = 0.3;

/// How many launches of a sweep must all be over the limit before a time is.
/// Launches of one program differ by more than its runs do. In a simulation
/// with a cache edge at the same size in every launch, and times 5% apart, an
/// element that costs twice as much past the edge read as over `Linear` in
/// 2.3% of single launches, 0.25% of pairs and no triple in 4000. Quadratic
/// code was over in every one. A fourth launch would only add time.
pub const time_launches = 3;

/// The fit has three parameters (a fixed cost, a factor and an exponent), so
/// fewer sizes leave little to contradict it.
pub const time_sizes = 5;

/// A cache edge is steep between one or two pairs of neighbouring sizes; a
/// cost that grows too fast is steep between most of them. This is how far
/// above the limit's exponent the slope of more than half must lie.
const time_slope_margin = 0.1;

/// Whether growth `g` keeps limit `c`. `times` holds the measurements when `g`
/// is of time, and is null for a count, which repeats from run to run.
pub fn judge(g: stats.Growth, c: Ceiling, times: ?Times) Verdict {
    if (withinCeiling(g, c)) return .within;
    if (!overCeiling(g, c)) return .unsettled;
    const t = times orelse return .over;
    if (g.power_low <= ceilingPower(c) + time_margin) return .unsettled;
    var steep: usize = 0;
    var pairs: usize = 0;
    var points: usize = 0;
    for (t.sizes, t.costs) |size, cost| {
        if (size <= 1 or cost <= 0) continue;
        points += 1;
        // The next larger size.
        var next: ?usize = null;
        for (t.sizes, t.costs, 0..) |other, other_cost, i| {
            if (other > size and other_cost > 0 and (next == null or other < t.sizes[next.?])) next = i;
        }
        const n = next orelse continue;
        pairs += 1;
        const slope = @log(t.costs[n] / cost) / @log(t.sizes[n] / size);
        if (slope > ceilingPower(c) + time_slope_margin) steep += 1;
    }
    if (points < time_sizes) return .few_sizes;
    return if (2 * steep > pairs) .over else .unsettled;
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

/// Median times (ns) of linear code, each row one launch, recorded on a shared
/// Windows machine with a 100 ns clock: a fold, `List.map` and `U64.to_str`
/// over a list. The sizes double from `first`.
const recorded = [_]struct { first: f64, times: []const []const f64 }{
    .{ .first = 10000, .times = &.{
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
    .{ .first = 100000, .times = &.{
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

/// Judge doubling sizes from `first` as `bench` does times whose runs agree
/// within 0.3%.
fn judgeTimes(first: f64, times: []const f64, limit: Ceiling) Verdict {
    var sizes: [8]f64 = undefined;
    var noise: [8]f64 = undefined;
    for (times, 0..) |t, i| {
        sizes[i] = first * std.math.pow(f64, 2, @floatFromInt(i));
        noise[i] = 0.003 + stats.time_noise + 50 / t;
    }
    const g = stats.fitWithNoise(sizes[0..times.len], times, noise[0..times.len]) orelse return .unsettled;
    if (g.step_to > 0 or g.low == .irregular) return .unsettled;
    return judge(g, limit, .{ .sizes = sizes[0..times.len], .costs = times });
}

test "no recorded time of linear code is over a linear limit" {
    var count: usize = 0;
    for (recorded) |set| for (set.times) |times| {
        count += 1;
        try std.testing.expect(judgeTimes(set.first, times, .{ .shape = .linear }) != .over);
        try std.testing.expect(judgeTimes(set.first, times, .{ .shape = .n_log_n }) != .over);
    };
    try std.testing.expectEqual(39, count);
}

test "a limit on time rarely fails linear code and always fails quadratic code" {
    var prng = std.Random.DefaultPrng.init(12);
    const random = prng.random();
    const Cost = enum { linear, cache_edge, n_1_5, quadratic };
    const launches = 200;
    // Three sizes, then five and seven, from 1000.
    for ([_]usize{ 3, 5, 7 }) |count| for (std.enums.values(Cost)) |cost| {
        var over_linear: usize = 0;
        var over_n_log_n: usize = 0;
        var within_linear: usize = 0;
        for (0..launches) |_| {
            // Where the data outgrows a cache and an element costs twice as much.
            const edge = random.float(f64) * @as(f64, @floatFromInt(count - 1));
            var times: [7]f64 = undefined;
            for (times[0..count], 0..) |*t, i| {
                const step: f64 = @floatFromInt(i);
                const n = 1000 * std.math.pow(f64, 2, step);
                const exact = switch (cost) {
                    .linear => 100 * n,
                    .cache_edge => 100 * n * (1 + 1 / (1 + @exp(-3 * (step - edge)))),
                    .n_1_5 => 20 * std.math.pow(f64, n, 1.5),
                    .quadratic => n * n,
                };
                // Launches differ by 5%, and the clock ticks every 100 ns.
                t.* = @round(exact * @exp(0.05 * random.floatNorm(f64)) / 100) * 100;
            }
            const linear = judgeTimes(1000, times[0..count], .{ .shape = .linear });
            over_linear += @intFromBool(linear == .over);
            within_linear += @intFromBool(linear == .within);
            over_n_log_n += @intFromBool(judgeTimes(1000, times[0..count], .{ .shape = .n_log_n }) == .over);
        }
        const enough = count >= time_sizes;
        switch (cost) {
            .linear => try std.testing.expectEqual(0, over_linear + over_n_log_n),
            .cache_edge => try std.testing.expect(over_linear <= launches * 5 / 100 and over_n_log_n == 0),
            // The price of the margin: over `Linear`, but not over `NLogN`.
            .n_1_5 => try std.testing.expect(within_linear == 0 and (over_linear >= launches * 95 / 100) == enough),
            .quadratic => {
                try std.testing.expectEqual(0, within_linear);
                try std.testing.expectEqual(@as(usize, if (enough) launches else 0), over_linear);
                try std.testing.expectEqual(@as(usize, if (enough) launches else 0), over_n_log_n);
            },
        }
    };
}

test "too few sizes are named only when a time is otherwise over its limit" {
    try std.testing.expectEqual(.few_sizes, judgeTimes(1000, &.{ 1e6, 4e6, 16e6, 64e6 }, .{ .shape = .linear }));
    try std.testing.expectEqual(.unsettled, judgeTimes(1000, &.{ 1e5, 2e5, 4e5 }, .{ .shape = .linear }));
}
