//! Builds the "roc-star-profile/0" model from raw profiler output: symbolize
//! every distinct address, expand inlined chains, intern frames and stacks,
//! join coverage with the line table, fit cost scaling, and emit JSON.

const std = @import("std");
const native = @import("../native.zig");
const capture = @import("capture.zig");
const symbols = @import("symbols.zig");
const origins = @import("origins.zig");
const source_files = @import("source_files.zig");

pub const schema = "roc-star-profile/0";

/// Measured on four examples (queueModel, dictIterRoundTrip,
/// stringSplitRoundTrip, jsonRoundTrip), same corpus, --fuzz vs plain build:
/// total variation distance between function-level self-time shares.
const uninstrumented_accuracy = "a total variation distance of 0.12-0.17 (0.52-0.58 for the raw cpu profile)";

/// One raw profile over `RawStacks` ids.
pub const RawProfile = struct {
    key: []const u8,
    unit: []const u8,
    interval_ns: ?u64 = null,
    /// `[raw stack id, weight]`
    weights: []const [2]u64,
};

pub const InputRow = struct {
    name: []const u8,
    source_kind: []const u8 = "corpus_accepted",
    ns_median: f64 = 0,
    ns_iqr: f64 = 0,
    insns_median: ?f64 = null,
    size: u64,
    accepted: bool,
    ns: u64,
    instructions: ?u64 = null,
    cycles: ?u64 = null,
    allocs: u64,
    alloc_bytes: u64,
    peak_live_bytes: u64,
    realloc_moved_bytes: u64,
    /// Absent on a build without sanitizer coverage (no `--fuzz`).
    stack_bytes: ?u64,
    edges: ?u64,
};

pub const Workload = struct {
    inputs: u64,
    iterations: u64,
    runs: u64,
    wall_ns: u64,
    source: []const u8,
};

pub const CoverageInput = struct {
    pcs: []const capture.PcEntry,
    /// Per edge: how many inputs of the metrics pass executed it.
    inputs_hit: []const u32,
};

pub const Input = struct {
    target: []const u8,
    executable: []const u8,
    /// Runtime address of the executable's Mach-O header (slide + vmaddr), so
    /// raw addresses in an unsymbolized profile can be resolved offline with
    /// `atos -o EXECUTABLE -l LOAD_ADDRESS`.
    load_address: usize = 0,
    raw: *const capture.RawStacks,
    profiles: []const RawProfile,
    inputs: []const InputRow,
    workload: Workload,
    coverage: ?CoverageInput,
    notes: []const []const u8,
    /// Built with `--fuzz`: sanitizer-coverage counters and comparison
    /// tracing are compiled into the Roc code.
    instrumented: bool = false,
    /// Extra directories searched for `<Module>.roc` sources.
    source_dirs: []const []const u8 = &.{},
    /// The shares of CPU samples and of allocations whose stack reaches the
    /// Roc entry point; null when there is no such profile.
    complete: Complete = .{},
};

pub const Complete = struct { cpu: ?f64 = null, alloc: ?f64 = null };

/// Below this share of complete stacks a profile does not say where a cost
/// comes from: the callers of the other stacks are missing.
pub const stacks_needed = 0.8;

pub const FrameKey = struct {
    name: []const u8,
    module: []const u8,
    line: u32,
    kind: symbols.Kind,
    inlined: bool,
    /// Sanitizer-coverage instrumentation (emitted with kind
    /// "instrumentation"): a `--fuzz` hook or anything it calls.
    instrumentation: bool = false,
};

/// Runtime symbols the `--fuzz` instrumentation calls from Roc code.
fn isInstrumentationName(name: []const u8) bool {
    const prefixes = [_][]const u8{ "__sanitizer_cov", "__sancov", "_sanitizer_cov", "sanitizer_cov" };
    for (prefixes) |prefix| if (std.mem.startsWith(u8, name, prefix)) return true;
    return false;
}

/// The TLS accessor Roc's stack-depth instrumentation calls at every
/// function entry to reach `__sancov_lowest_stack`.
fn isTlvAccessor(name: []const u8) bool {
    return std.mem.eql(u8, name, "_tlv_get_addr") or std.mem.eql(u8, name, "tlv_get_addr") or std.mem.eql(u8, name, "__tlv_get_addr");
}

const FrameContext = struct {
    pub fn hash(_: FrameContext, k: FrameKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(k.name);
        h.update(&.{0});
        h.update(k.module);
        h.update(std.mem.asBytes(&k.line));
        h.update(&.{ @backingInt(k.kind), @intFromBool(k.inlined), @intFromBool(k.instrumentation) });
        return h.final();
    }
    pub fn eql(_: FrameContext, a: FrameKey, b: FrameKey) bool {
        return a.line == b.line and a.kind == b.kind and a.inlined == b.inlined and a.instrumentation == b.instrumentation and
            std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.module, b.module);
    }
};

const StackContext = struct {
    pub fn hash(_: StackContext, k: []const u32) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(k));
    }
    pub fn eql(_: StackContext, a: []const u32, b: []const u32) bool {
        return std.mem.eql(u32, a, b);
    }
};

const Builder = struct {
    arena: std.mem.Allocator,
    symbolizer: ?*symbols.Symbolizer,
    instrumented: bool = false,
    frames: std.ArrayList(FrameKey) = .empty,
    frame_ids: std.HashMapUnmanaged(FrameKey, u32, FrameContext, 80) = .empty,
    stacks: std.ArrayList([]const u32) = .empty,
    stack_ids: std.HashMapUnmanaged([]const u32, u32, StackContext, 80) = .empty,
    /// Address passed to the symbolizer -> frame ids, innermost first.
    pc_cache: std.AutoHashMapUnmanaged(usize, []const u32) = .empty,

    fn frame(self: *Builder, key: FrameKey) !u32 {
        const entry = try self.frame_ids.getOrPut(self.arena, key);
        if (!entry.found_existing) {
            const owned: FrameKey = .{
                .name = try self.arena.dupe(u8, key.name),
                .module = try self.arena.dupe(u8, key.module),
                .line = key.line,
                .kind = key.kind,
                .inlined = key.inlined,
                .instrumentation = key.instrumentation,
            };
            entry.key_ptr.* = owned;
            entry.value_ptr.* = @intCast(self.frames.items.len);
            try self.frames.append(self.arena, owned);
        }
        return entry.value_ptr.*;
    }

    fn resolve(self: *Builder, address: usize) ![]const u32 {
        if (self.pc_cache.get(address)) |cached| return cached;
        var ids: std.ArrayList(u32) = .empty;
        if (self.symbolizer) |sym| {
            var out: [symbols.max_frames_per_pc]symbols.Frame = undefined;
            const resolved = sym.resolve(address, &out);
            // The symbolizer covers the executable only; name shared-library
            // frames (libsystem malloc, memmove) from the dynamic symbol table.
            if (resolved.len == 1 and resolved[0].kind == .unknown and !sym.isRoc(address)) {
                if (capture.symbolName(address)) |name| {
                    try ids.append(self.arena, try self.frame(.{ .name = name, .module = "", .line = 0, .kind = .host, .inlined = false }));
                }
            }
            if (ids.items.len == 0) for (resolved) |f| {
                try ids.append(self.arena, try self.frame(.{ .name = f.name, .module = f.module, .line = f.line, .kind = f.kind, .inlined = f.inlined }));
            };
        }
        if (ids.items.len == 0) {
            const name = try std.fmt.allocPrint(self.arena, "0x{x}", .{address});
            try ids.append(self.arena, try self.frame(.{ .name = name, .module = "", .line = 0, .kind = .unknown, .inlined = false }));
        }
        const owned = try ids.toOwnedSlice(self.arena);
        try self.pc_cache.put(self.arena, address, owned);
        return owned;
    }

    /// In a `--fuzz` build, re-intern the first sanitizer-coverage frame of
    /// a root-first stack, and every frame it calls, as instrumentation.
    fn markInstrumentation(self: *Builder, ids: []u32) !void {
        var inside = false;
        for (ids, 0..) |*id, i| {
            const f = self.frames.items[id.*];
            if (!inside) {
                if (isInstrumentationName(f.name)) {
                    inside = true;
                } else if (isTlvAccessor(f.name) and i > 0) {
                    const parent = self.frames.items[ids[i - 1]].kind;
                    // Roc code and the Roc runtime (refcount helpers, builtin
                    // wrappers) use no TLS of their own; the host might.
                    inside = parent == .roc or parent == .platform or parent == .builtin or parent == .runtime;
                }
            }
            if (inside and !f.instrumentation) {
                var key = f;
                key.instrumentation = true;
                id.* = try self.frame(key);
            }
        }
    }

    fn leafIsInstrumentation(self: *const Builder, stack_id: u64) bool {
        const s = self.stacks.items[@intCast(stack_id)];
        return s.len > 0 and self.frames.items[s[s.len - 1]].instrumentation;
    }

    /// Raw key `[leaf_or_0, return addresses innermost first]` -> model stack.
    fn stack(self: *Builder, raw: []const usize) !u32 {
        var ids: std.ArrayList(u32) = .empty;
        // Root first: outermost return address first, each pc's inline chain
        // reversed so the outer (non-inlined) function precedes its inlinees.
        var index = raw.len;
        while (index > 1) {
            index -= 1;
            const chain = try self.resolve(raw[index] -| 1);
            var j = chain.len;
            while (j > 0) {
                j -= 1;
                try ids.append(self.arena, chain[j]);
            }
        }
        if (raw.len > 0 and raw[0] != 0) {
            const chain = try self.resolve(raw[0]);
            var j = chain.len;
            while (j > 0) {
                j -= 1;
                try ids.append(self.arena, chain[j]);
            }
        }
        if (ids.items.len == 0) {
            try ids.append(self.arena, try self.frame(.{ .name = "[host] outside the Roc call", .module = "", .line = 0, .kind = .host, .inlined = false }));
        }
        if (self.instrumented) try self.markInstrumentation(ids.items);
        const entry = try self.stack_ids.getOrPut(self.arena, ids.items);
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(self.stacks.items.len);
            try self.stacks.append(self.arena, ids.items);
        }
        return entry.value_ptr.*;
    }
};

/// A frame and stack table shared by several profiles (the bench command's
/// cases): symbolize raw stacks once and intern them into one table.
pub const Table = struct {
    builder: Builder,
    symbolizer_storage: symbols.Symbolizer = undefined,
    debug_info: bool = false,
    notes: std.ArrayList([]const u8) = .empty,
    located: ?SourceMap = null,

    /// The table keeps a pointer to its own symbolizer, so it lives where
    /// `create` puts it.
    pub fn create(arena: std.mem.Allocator, instrumented: bool) !*Table {
        const t = try arena.create(Table);
        t.* = .{ .builder = .{ .arena = arena, .symbolizer = null, .instrumented = instrumented } };
        if (symbols.Symbolizer.openSelf(std.heap.c_allocator)) |opened| {
            t.symbolizer_storage = opened;
            t.builder.symbolizer = &t.symbolizer_storage;
            t.debug_info = t.symbolizer_storage.hasDebugInfo();
        } else |err| {
            try t.notes.append(arena, try std.fmt.allocPrint(arena, "symbolizer unavailable ({s}): frames are raw addresses", .{@errorName(err)}));
        }
        if (!t.debug_info) try t.notes.append(arena, "no debug info: rebuild with --debug for Roc function names and lines");
        return t;
    }

    pub fn deinit(self: *Table) void {
        if (self.builder.symbolizer) |s| s.deinit();
        self.builder.symbolizer = null;
    }

    /// Raw key `[leaf_or_0, return addresses innermost first]` -> stack id
    /// (root first, inline chains expanded).
    pub fn stack(self: *Table, raw_key: []const usize) !u32 {
        return self.builder.stack(raw_key);
    }

    pub fn frames(self: *const Table) []const FrameKey {
        return self.builder.frames.items;
    }

    pub fn stacks(self: *const Table) []const []const u32 {
        return self.builder.stacks.items;
    }

    /// Leave a stack out of the report. Its id stays, and names no frames.
    pub fn leaveOut(self: *Table, id: usize) void {
        self.builder.stacks.items[id] = &.{};
    }

    /// The declaration line of a Roc function from its debug info
    /// (`DW_AT_decl_line`), also for a function that exists only inlined;
    /// 0 when unknown.
    pub fn declLine(self: *const Table, name: []const u8, module: []const u8) u32 {
        const sym = self.builder.symbolizer orelse return 0;
        for (sym.functions()) |f| {
            if (f.decl_line != 0 and std.mem.eql(u8, f.name, name) and std.mem.eql(u8, f.module, module)) return f.decl_line;
        }
        return sym.declLine(name, module);
    }

    /// See `Symbolizer.declaredElsewhere`.
    pub fn declaredElsewhere(self: *const Table, name: []const u8, module: []const u8) []const u8 {
        const sym = self.builder.symbolizer orelse return "";
        return sym.declaredElsewhere(name, module);
    }

    pub fn frameKind(f: FrameKey) []const u8 {
        return if (f.instrumentation) "instrumentation" else @tagName(f.kind);
    }

    pub fn writeFrames(self: *const Table, j: *std.json.Stringify) !void {
        try j.beginArray();
        for (self.builder.frames.items) |f| {
            try j.beginObject();
            try j.objectField("name");
            try j.write(f.name);
            try j.objectField("module");
            try j.write(f.module);
            try j.objectField("line");
            try j.write(f.line);
            try j.objectField("kind");
            try j.write(frameKind(f));
            try j.objectField("inlined");
            try j.write(f.inlined);
            try j.endObject();
        }
        try j.endArray();
    }

    /// The source files of the app and platform modules among the frames,
    /// found once (see `locateSources`).
    pub fn sources(self: *Table, arena: std.mem.Allocator, source_dirs: []const []const u8, executable: []const u8) !*const SourceMap {
        if (self.located) |*m| return m;
        var modules: std.ArrayList([]const u8) = .empty;
        for (self.builder.frames.items) |f| if ((f.kind == .roc or f.kind == .platform) and f.module.len > 0) try modules.append(arena, f.module);
        self.located = try locateSources(arena, source_dirs, executable, modules.items, .of(self.builder.symbolizer));
        return &self.located.?;
    }

    /// `"sources": {MODULE: TEXT}` and `"source_paths": {MODULE: PATH}` for
    /// the app and platform modules among the frames, when their files are
    /// found; writes nothing when none is.
    pub fn writeSources(self: *Table, arena: std.mem.Allocator, j: *std.json.Stringify, source_dirs: []const []const u8, executable: []const u8) !void {
        try writeSourceMap(j, try self.sources(arena, source_dirs, executable));
    }
};

pub const Fit = struct { metric: []const u8, exponent: f64, r2: f64, points: usize };

/// Least-squares fit of log(metric) against log(size) over inputs whose size
/// and metric are positive. Needs 5 points and a 4x spread of sizes.
pub fn fit(metric: []const u8, sizes: []const f64, values: []const f64) ?Fit {
    var n: f64 = 0;
    var sx: f64 = 0;
    var sy: f64 = 0;
    var sxx: f64 = 0;
    var sxy: f64 = 0;
    var syy: f64 = 0;
    var min_size: f64 = std.math.inf(f64);
    var max_size: f64 = 0;
    for (sizes, values) |size, v| {
        if (size <= 0 or v <= 0) continue;
        const x = @log(size);
        const y = @log(v);
        n += 1;
        sx += x;
        sy += y;
        sxx += x * x;
        sxy += x * y;
        syy += y * y;
        min_size = @min(min_size, size);
        max_size = @max(max_size, size);
    }
    if (n < 5 or max_size < 4 * min_size) return null;
    const vx = n * sxx - sx * sx;
    const vy = n * syy - sy * sy;
    // A constant metric (or constant size) has no exponent worth reporting.
    if (vx <= 1e-9 * n * n or vy <= 1e-9 * n * n) return null;
    const slope = (n * sxy - sx * sy) / vx;
    const r2 = ((n * sxy - sx * sy) * (n * sxy - sx * sy)) / (vx * vy);
    if (!std.math.isFinite(slope) or !std.math.isFinite(r2)) return null;
    return .{ .metric = metric, .exponent = slope, .r2 = r2, .points = @intFromFloat(n) };
}

const EdgePc = struct { pc: usize, hit: u32 };

fn lessEdge(_: void, a: EdgePc, b: EdgePc) bool {
    return a.pc < b.pc;
}

const LineKey = struct { module: []const u8, line: u32 };

fn lessLine(_: void, a: LineHits, b: LineHits) bool {
    const order = std.mem.order(u8, a.module, b.module);
    if (order != .eq) return order == .lt;
    return a.line < b.line;
}

const LineHits = struct { module: []const u8, line: u32, hits: u32 };

/// Build the model and return its JSON. `arena` owns everything returned.
pub fn build(arena: std.mem.Allocator, input: Input) ![]u8 {
    var symbolizer_storage: symbols.Symbolizer = undefined;
    var symbolizer: ?*symbols.Symbolizer = null;
    var notes: std.ArrayList([]const u8) = .empty;
    try notes.appendSlice(arena, input.notes);
    if (symbols.Symbolizer.openSelf(std.heap.c_allocator)) |opened| {
        symbolizer_storage = opened;
        symbolizer = &symbolizer_storage;
    } else |err| {
        try notes.append(arena, try std.fmt.allocPrint(arena, "symbolizer unavailable ({s}): frames are raw addresses", .{@errorName(err)}));
    }
    defer if (symbolizer) |s| s.deinit();
    const debug_info = if (symbolizer) |s| s.hasDebugInfo() else false;
    if (!debug_info) try notes.append(arena, "no debug info: rebuild with --debug for Roc function names and lines");

    var b: Builder = .{ .arena = arena, .symbolizer = symbolizer, .instrumented = input.instrumented };
    if (input.instrumented) {
        try notes.append(arena, "build: instrumented (--fuzz): sanitizer-coverage counters give edges, coverage and stack_bytes, but the comparison tracing and counters the instrumentation adds inflate CPU time several-fold; frames of the instrumentation have kind \"instrumentation\", and cpu_uninstrumented drops the samples whose leaf is one. For CPU profiles, prefer a build without --fuzz (roc build --debug)");
    } else {
        try notes.append(arena, "build: not instrumented (no --fuzz): CPU time is undistorted, but there are no sanitizer-coverage counters, so edges, coverage and stack_bytes are absent; profile a --fuzz build for coverage");
    }

    // Profiles: raw ids -> model stacks, merging raw stacks that symbolize
    // to the same frames.
    const ProfileOut = struct { key: []const u8, unit: []const u8, interval_ns: ?u64, total: u64, weights: []const [2]u64 };
    var profiles: std.ArrayList(ProfileOut) = .empty;
    for (input.profiles) |p| {
        var merged: std.AutoArrayHashMapUnmanaged(u32, u64) = .empty;
        var total: u64 = 0;
        for (p.weights) |w| {
            if (w[1] == 0) continue;
            const id = try b.stack(input.raw.keys.items[@intCast(w[0])]);
            const entry = try merged.getOrPut(arena, id);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += w[1];
            total += w[1];
        }
        const weights = try arena.alloc([2]u64, merged.count());
        for (merged.keys(), merged.values(), 0..) |k, v, i| weights[i] = .{ k, v };
        std.mem.sort([2]u64, weights, {}, struct {
            fn less(_: void, x: [2]u64, y: [2]u64) bool {
                return x[0] < y[0];
            }
        }.less);
        try profiles.append(arena, .{ .key = p.key, .unit = p.unit, .interval_ns = p.interval_ns, .total = total, .weights = weights });
        if (input.instrumented and std.mem.eql(u8, p.key, "cpu")) {
            var kept: std.ArrayList([2]u64) = .empty;
            var kept_total: u64 = 0;
            for (weights) |w| {
                if (b.leafIsInstrumentation(w[0])) continue;
                try kept.append(arena, w);
                kept_total += w[1];
            }
            try profiles.append(arena, .{ .key = "cpu_uninstrumented", .unit = p.unit, .interval_ns = p.interval_ns, .total = kept_total, .weights = kept.items });
            try notes.append(arena, try std.fmt.allocPrint(arena, "cpu_uninstrumented: the cpu samples minus the {d:.1}% whose leaf is instrumentation; it removes the time spent inside the hooks but not their effect on the code around them (extra loads, stores and spills, larger frames, displaced registers). Measured on four examples, its function-level self-time shares were " ++ uninstrumented_accuracy ++ " from a build without --fuzz on the same inputs: good for finding the hot functions, not for their exact shares", .{
                if (total == 0) 0 else 100.0 * @as(f64, @floatFromInt(total - kept_total)) / @as(f64, @floatFromInt(total)),
            }));
        }
    }

    // Coverage.
    var edges_total: usize = 0;
    var edges_hit: usize = 0;
    var line_hits: std.ArrayList(LineHits) = .empty;
    const FunctionCoverage = struct { name: []const u8, module: []const u8, line: u32, kind: []const u8, edges: u32, edges_hit: u32 };
    var function_cov: std.ArrayList(FunctionCoverage) = .empty;
    if (input.coverage) |cov| {
        edges_total = cov.pcs.len;
        const edges = try arena.alloc(EdgePc, cov.pcs.len);
        for (cov.pcs, 0..) |entry, i| {
            const hit = if (i < cov.inputs_hit.len) cov.inputs_hit[i] else 0;
            edges[i] = .{ .pc = entry.pc, .hit = hit };
            if (hit != 0) edges_hit += 1;
        }
        std.mem.sort(EdgePc, edges, {}, lessEdge);
        if (symbolizer) |sym| {
            const rows = sym.lineRows();
            if (rows.len > 0) {
                var app_modules: std.StringHashMapUnmanaged(void) = .empty;
                for (rows) |r| if (r.kind == .roc) try app_modules.put(arena, r.module, {});
                var map: std.HashMapUnmanaged(LineKey, u32, struct {
                    pub fn hash(_: @This(), k: LineKey) u64 {
                        var h = std.hash.Wyhash.init(0);
                        h.update(k.module);
                        h.update(std.mem.asBytes(&k.line));
                        return h.final();
                    }
                    pub fn eql(_: @This(), x: LineKey, y: LineKey) bool {
                        return x.line == y.line and std.mem.eql(u8, x.module, y.module);
                    }
                }, 80) = .empty;
                var row: usize = 0;
                for (edges) |edge| {
                    // Rows are sorted by address: advance to the last row at
                    // or below this edge's pc.
                    while (row + 1 < rows.len and rows[row + 1].pc <= edge.pc) row += 1;
                    if (rows[row].pc > edge.pc or rows[row].line == 0) continue;
                    // The app's file, not the platform's of the same name.
                    if (rows[row].kind == .unknown and rows[row].module.len > 0) continue;
                    if (rows[row].kind == .platform and app_modules.contains(rows[row].module)) continue;
                    const entry = try map.getOrPut(arena, .{ .module = rows[row].module, .line = rows[row].line });
                    if (!entry.found_existing) entry.value_ptr.* = 0;
                    entry.value_ptr.* = @max(entry.value_ptr.*, edge.hit);
                }
                var it = map.iterator();
                while (it.next()) |entry| try line_hits.append(arena, .{ .module = entry.key_ptr.module, .line = entry.key_ptr.line, .hits = entry.value_ptr.* });
                std.mem.sort(LineHits, line_hits.items, {}, lessLine);
            }
            // Nearly all Roc code is inlined into a few out-of-line bodies,
            // so an edge counts for every function in its pc's inline chain.
            const FnKey = struct { name: []const u8, module: []const u8 };
            var fn_index: std.HashMapUnmanaged(FnKey, usize, struct {
                pub fn hash(_: @This(), k: FnKey) u64 {
                    var h = std.hash.Wyhash.init(0);
                    h.update(k.name);
                    h.update(&.{0});
                    h.update(k.module);
                    return h.final();
                }
                pub fn eql(_: @This(), x: FnKey, y: FnKey) bool {
                    return std.mem.eql(u8, x.name, y.name) and std.mem.eql(u8, x.module, y.module);
                }
            }, 80) = .empty;
            for (sym.functions()) |f| {
                const entry = try fn_index.getOrPut(arena, .{ .name = f.name, .module = f.module });
                if (!entry.found_existing) {
                    entry.value_ptr.* = function_cov.items.len;
                    try function_cov.append(arena, .{ .name = f.name, .module = f.module, .line = f.decl_line, .kind = @tagName(f.kind), .edges = 0, .edges_hit = 0 });
                }
            }
            var out_frames: [symbols.max_frames_per_pc]symbols.Frame = undefined;
            for (edges) |edge| {
                const chain = sym.resolve(edge.pc, &out_frames);
                for (chain, 0..) |f, k| {
                    if (f.kind == .unknown or f.kind == .host or f.kind == .runtime) continue;
                    // The same function twice in one chain (recursion
                    // inlined into itself) counts the edge once.
                    var seen = false;
                    for (chain[0..k]) |g| if (std.mem.eql(u8, g.name, f.name) and std.mem.eql(u8, g.module, f.module)) {
                        seen = true;
                    };
                    if (seen) continue;
                    const entry = try fn_index.getOrPut(arena, .{ .name = f.name, .module = f.module });
                    if (!entry.found_existing) {
                        entry.value_ptr.* = function_cov.items.len;
                        try function_cov.append(arena, .{ .name = f.name, .module = f.module, .line = 0, .kind = @tagName(f.kind), .edges = 0, .edges_hit = 0 });
                    }
                    const fc = &function_cov.items[entry.value_ptr.*];
                    fc.edges += 1;
                    if (edge.hit != 0) fc.edges_hit += 1;
                }
            }
        }
    }

    // Scaling.
    var fits: std.ArrayList(Fit) = .empty;
    {
        const n = input.inputs.len;
        const sizes = try arena.alloc(f64, n);
        const values = try arena.alloc(f64, n);
        for (input.inputs, 0..) |row, i| sizes[i] = @floatFromInt(row.size);
        inline for (.{ "ns", "instructions", "cycles", "allocs", "alloc_bytes", "stack_bytes" }) |metric| {
            for (input.inputs, 0..) |row, i| {
                const v = @field(row, metric);
                values[i] = if (@TypeOf(v) == ?u64) @floatFromInt(v orelse 0) else @floatFromInt(v);
            }
            if (fit(metric, sizes, values)) |f| try fits.append(arena, f);
        }
    }

    // Emit.
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try j.beginObject();
    try j.objectField("schema");
    try j.write(schema);
    try j.objectField("target");
    try j.write(input.target);
    try j.objectField("executable");
    try j.write(input.executable);
    try j.objectField("load_address");
    try j.print("\"0x{x}\"", .{input.load_address});
    try j.objectField("debug_info");
    try j.write(debug_info);
    try j.objectField("instrumented");
    try j.write(input.instrumented);
    try j.objectField("workload");
    try j.write(input.workload);

    try j.objectField("frames");
    try j.beginArray();
    for (b.frames.items) |f| {
        try j.beginObject();
        try j.objectField("name");
        try j.write(f.name);
        try j.objectField("module");
        try j.write(f.module);
        try j.objectField("line");
        try j.write(f.line);
        try j.objectField("kind");
        try j.write(if (f.instrumentation) "instrumentation" else @tagName(f.kind));
        try j.objectField("inlined");
        try j.write(f.inlined);
        try j.endObject();
    }
    try j.endArray();

    try j.objectField("stacks");
    try j.write(b.stacks.items);

    try j.objectField("complete");
    try j.write(input.complete);

    try j.objectField("profiles");
    try j.beginObject();
    for (profiles.items) |p| {
        try j.objectField(p.key);
        try j.beginObject();
        try j.objectField("unit");
        try j.write(p.unit);
        if (p.interval_ns) |interval| {
            try j.objectField("interval_ns");
            try j.write(interval);
        }
        try j.objectField("total");
        try j.write(p.total);
        try j.objectField("weights");
        try j.write(p.weights);
        try j.endObject();
    }
    try j.endObject();

    try j.objectField("inputs");
    try j.beginArray();
    for (input.inputs) |row| {
        try j.beginObject();
        inline for (@typeInfo(InputRow).@"struct".field_names) |field_name| {
            const v = @field(row, field_name);
            if (@TypeOf(v) == ?u64) {
                if (v) |present| {
                    try j.objectField(field_name);
                    try j.write(present);
                }
            } else {
                try j.objectField(field_name);
                try j.write(v);
            }
        }
        try j.endObject();
    }
    try j.endArray();

    if (input.coverage != null) {
        try j.objectField("coverage");
        try j.beginObject();
        try j.objectField("edges_total");
        try j.write(edges_total);
        try j.objectField("edges_hit");
        try j.write(edges_hit);
        try j.objectField("lines");
        try j.write(line_hits.items);
        try j.objectField("functions");
        try j.write(function_cov.items);
        try j.endObject();
    }

    // Sources of the app and platform modules that appear, when found.
    {
        var modules: std.ArrayList([]const u8) = .empty;
        for (b.frames.items) |f| if ((f.kind == .roc or f.kind == .platform) and f.module.len > 0) try modules.append(arena, f.module);
        for (line_hits.items) |l| if (l.module.len > 0 and !std.mem.eql(u8, l.module, "Builtin")) try modules.append(arena, l.module);
        const located = try locateSources(arena, input.source_dirs, input.executable, modules.items, .of(symbolizer));
        try writeSourceMap(&j, &located);
    }

    try j.objectField("scaling");
    try j.write(fits.items);
    try j.objectField("notes");
    try j.write(notes.items);
    try j.endObject();
    return out.toOwnedSlice();
}

test "power-law fit recovers the exponent" {
    const sizes = [_]f64{ 1, 2, 4, 8, 16, 32 };
    var values: [6]f64 = undefined;
    for (sizes, 0..) |s, i| values[i] = 3 * s * s;
    const f = fit("ns", &sizes, &values).?;
    try std.testing.expectApproxEqAbs(@as(f64, 2), f.exponent, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1), f.r2, 1e-9);
}

fn io() std.Io {
    std.Io.Threaded.global_single_threaded.allocator = std.heap.c_allocator;
    return std.Io.Threaded.global_single_threaded.io();
}

pub const Source = struct {
    path: []const u8,
    text: []const u8,
    /// Whether the build's checksum says that this is the text that was
    /// compiled; false when the build only gives the file's path, and null when
    /// it gives neither, as builds of an older compiler do.
    verified: ?bool = null,
};
pub const SourceMap = std.StringArrayHashMapUnmanaged(Source);

fn writeSourceMap(j: *std.json.Stringify, located: *const SourceMap) !void {
    if (mismatched.count() > 0) {
        try j.objectField("source_mismatches");
        try j.beginObject();
        for (mismatched.keys(), mismatched.values()) |module, refusal| {
            try j.objectField(module);
            try j.write(refusal);
        }
        try j.endObject();
    }
    if (located.count() == 0) return;
    try j.objectField("sources");
    try j.beginObject();
    for (located.keys(), located.values()) |module, source| {
        try j.objectField(module);
        try j.write(source.text);
    }
    try j.endObject();
    try j.objectField("source_paths");
    try j.beginObject();
    for (located.keys(), located.values()) |module, source| {
        try j.objectField(module);
        try j.write(source.path);
    }
    try j.endObject();
    try j.objectField("source_verified");
    try j.beginObject();
    for (located.keys(), located.values()) |module, source| if (source.verified) |verified| {
        try j.objectField(module);
        try j.write(verified);
    };
    try j.endObject();
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    if (unverifiedNote(arena.allocator(), located) catch null) |note| {
        try j.objectField("source_unverified");
        try j.write(note);
    }
}

/// What a report says of sources found by their path alone; null when there
/// are none.
pub fn unverifiedNote(arena: std.mem.Allocator, located: *const SourceMap) !?[]const u8 {
    var names: std.ArrayList(u8) = .empty;
    for (located.keys(), located.values()) |module, source| if (source.verified == false) {
        if (names.items.len > 0) try names.appendSlice(arena, ", ");
        try names.appendSlice(arena, module);
    };
    if (names.items.len == 0) return null;
    return try std.fmt.allocPrint(arena, "the version of these sources is not verified, because this build states no checksums: {s}", .{names.items});
}

/// How deep below each search root `<Module>.roc` is looked for, and how
/// many directories one search may open.
const search_depth = 4;
const search_directory_limit = 4000;

fn skippedDirectory(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, ".")) return true;
    const skipped = [_][]const u8{ "node_modules", "zig-out", "zig-cache", "target", "dist" };
    for (skipped) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

/// Why no file is used for a module that had candidates. `path` is the file
/// that came closest.
pub const Refusal = struct {
    path: []const u8,
    reason: []const u8,
    /// The file is the module's source, edited since the build.
    changed: bool = false,
};

/// By module.
pub var mismatched: std.StringArrayHashMapUnmanaged(Refusal) = .empty;

/// Seconds since the epoch of a file's last change, 0 when unknown.
fn modified(path: []const u8) i128 {
    const st = std.Io.Dir.cwd().statFile(io(), path, .{}) catch return 0;
    return st.mtime.nanoseconds;
}

/// Where Roc keeps downloaded packages: `$ROC_CACHE_DIR/packages`, else
/// `$XDG_CACHE_HOME/roc/packages`, else on Windows
/// `%LOCALAPPDATA%\roc\packages`, else `~/.cache/roc/packages`. After the first
/// this is the compiler's own order.
fn packageCache(arena: std.mem.Allocator) ?[]const u8 {
    return packageCacheIn(arena, native.windows, struct {
        fn get(name: [*:0]const u8) ?[]const u8 {
            return std.mem.span(std.c.getenv(name) orelse return null);
        }
    }.get);
}

fn packageCacheIn(arena: std.mem.Allocator, windows: bool, get: *const fn ([*:0]const u8) ?[]const u8) ?[]const u8 {
    if (get("ROC_CACHE_DIR")) |d| return std.fs.path.join(arena, &.{ d, "packages" }) catch null;
    if (get("XDG_CACHE_HOME")) |d| return std.fs.path.join(arena, &.{ d, "roc", "packages" }) catch null;
    if (windows) if (get("LOCALAPPDATA")) |d| return std.fs.path.join(arena, &.{ d, "roc", "packages" }) catch null;
    if (get("HOME")) |d| return std.fs.path.join(arena, &.{ d, ".cache", "roc", "packages" }) catch null;
    return null;
}

test "the package cache is where this system's compiler keeps it" {
    const Env = struct {
        var set: []const [2][]const u8 = &.{};
        fn get(name: [*:0]const u8) ?[]const u8 {
            for (set) |entry| if (std.mem.eql(u8, entry[0], std.mem.span(name))) return entry[1];
            return null;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all: []const [2][]const u8 = &.{ .{ "ROC_CACHE_DIR", "given" }, .{ "XDG_CACHE_HOME", "xdg" }, .{ "LOCALAPPDATA", "local" }, .{ "HOME", "home" } };
    const on_windows = [_][]const []const u8{ &.{ "given", "packages" }, &.{ "xdg", "roc", "packages" }, &.{ "local", "roc", "packages" }, &.{ "home", ".cache", "roc", "packages" } };
    const elsewhere = [_][]const []const u8{ on_windows[0], on_windows[1], on_windows[3], on_windows[3] };
    // Without the first variables, one after the other.
    for (0..all.len) |i| {
        Env.set = all[i..];
        try std.testing.expectEqualStrings(try std.fs.path.join(arena, on_windows[i]), packageCacheIn(arena, true, &Env.get).?);
        try std.testing.expectEqualStrings(try std.fs.path.join(arena, elsewhere[i]), packageCacheIn(arena, false, &Env.get).?);
    }
    Env.set = &.{};
    try std.testing.expectEqual(@as(?[]const u8, null), packageCacheIn(arena, true, &Env.get));
}

/// What the debug info says about the modules' sources.
pub const Evidence = struct {
    functions: []const symbols.Function = &.{},
    rows: []const symbols.LineRow = &.{},
    files: []const source_files.File = &.{},

    pub fn of(symbolizer: ?*const symbols.Symbolizer) Evidence {
        const sym = symbolizer orelse return .{};
        return .{ .functions = sym.declaredFunctions(), .rows = sym.lineRows(), .files = sym.sourceFiles() };
    }

    /// The module's file, when the build gives its path.
    fn fileOf(evidence: Evidence, module: []const u8) ?source_files.File {
        for (evidence.files) |f| if (f.hasPath() and std.mem.eql(u8, f.label, module)) return f;
        return null;
    }
};

/// Find the source file of each module: `<Module>.roc` under the given
/// directories, then the current directory, then the executable's
/// directory, each searched `search_depth` levels down. A build that gives the
/// file's path or checksum says which it is (see `chooseByFile`). An older
/// compiler names a module but not its file, so a module name can match several files: every multi-file example has a
/// `main.roc`, and so does the platform. A file is used only when it declares
/// the module's functions where the debug info has them (see `Fit.of`); the
/// others are recorded in `mismatched`.
pub fn locateSources(arena: std.mem.Allocator, extra: []const []const u8, executable: []const u8, modules: []const []const u8, evidence: Evidence) !SourceMap {
    var wanted: std.StringArrayHashMapUnmanaged(std.ArrayList(Found)) = .empty;
    // The names of the files to look for, each for one or more modules.
    var named: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (modules) |m| {
        const e = try wanted.getOrPut(arena, m);
        if (e.found_existing) continue;
        e.value_ptr.* = .empty;
        try named.put(arena, if (evidence.fileOf(m)) |f| f.base else m, {});
    }
    var result: SourceMap = .empty;
    if (wanted.count() == 0) return result;

    var roots: std.ArrayList([]const u8) = .empty;
    try roots.appendSlice(arena, extra);
    try roots.append(arena, ".");
    try roots.append(arena, std.fs.path.dirname(executable) orelse ".");
    // Dependencies' sources are in Roc's package cache; the line-table check
    // below keeps a same-named module of another package out.
    if (packageCache(arena)) |cache| try roots.append(arena, cache);
    const Pending = struct { path: []const u8, depth: usize };
    var queue: std.ArrayList(Pending) = .empty;
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    var opened: usize = 0;
    for (roots.items, 0..) |root, root_index| {
        queue.clearRetainingCapacity();
        try queue.append(arena, .{ .path = root, .depth = 0 });
        var next: usize = 0;
        while (next < queue.items.len and opened < search_directory_limit) : (next += 1) {
            const at = queue.items[next];
            const real = std.Io.Dir.cwd().realPathFileAlloc(io(), at.path, arena) catch continue;
            if ((try visited.getOrPut(arena, real)).found_existing) continue;
            var dir = std.Io.Dir.cwd().openDir(io(), at.path, .{ .iterate = true }) catch continue;
            defer dir.close(io());
            opened += 1;
            var it = dir.iterate();
            while (it.next(io()) catch null) |entry| {
                if (entry.kind == .directory) {
                    if (at.depth < search_depth and !skippedDirectory(entry.name)) {
                        try queue.append(arena, .{ .path = try joinDisplay(arena, at.path, entry.name), .depth = at.depth + 1 });
                    }
                    continue;
                }
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".roc")) continue;
                const name = entry.name[0 .. entry.name.len - 4];
                if (!named.contains(name)) continue;
                const found: Found = .{ .path = try joinDisplay(arena, at.path, entry.name), .real = try std.fs.path.join(arena, &.{ real, entry.name }), .given = root_index < extra.len };
                for (wanted.keys(), wanted.values()) |module, *list| {
                    if (std.mem.eql(u8, name, if (evidence.fileOf(module)) |f| f.base else module)) try list.append(arena, found);
                }
            }
        }
    }

    const folders = try rootFolders(arena, wanted.keys(), wanted.values(), evidence);
    const built = if (executable.len > 0) modified(executable) else 0;
    for (wanted.keys(), wanted.values()) |module, paths| {
        var candidates: std.ArrayList(Candidate) = .empty;
        var files: std.ArrayList(Found) = .empty;
        try files.appendSlice(arena, paths.items);
        const relative = if (evidence.fileOf(module)) |f| f.path[0] != '<' else false;
        if (relative) for (folders) |folder| {
            // Also where the search does not look, as `../../platform` may be.
            const real = try std.fs.path.resolve(arena, &.{ folder.real, evidence.fileOf(module).?.path });
            for (files.items) |file| {
                if (std.mem.eql(u8, file.real, real)) break;
            } else try files.append(arena, .{ .path = real, .real = real, .given = folder.given });
        };
        for (files.items) |file| {
            const text = readSource(arena, file.path) orelse continue;
            const placed = if (evidence.fileOf(module)) |f| (if (relative and folders.len > 0) for (folders) |folder| {
                if (std.mem.eql(u8, file.real, try std.fs.path.resolve(arena, &.{ folder.real, f.path }))) break true;
            } else false else (if (f.onDisk()) |end| endsPath(file.real, end) else false)) else false;
            try candidates.append(arena, .{ .path = file.path, .text = text, .placed = placed, .newer = built != 0 and modified(file.path) > built, .given = file.given });
        }
        const choice = if (evidence.fileOf(module)) |file| try chooseByFile(arena, module, file, candidates.items, evidence) else try chooseSource(arena, module, candidates.items, evidence);
        switch (choice) {
            .none => {},
            .found => |source| try result.put(arena, module, source),
            .refused => |r| {
                const keep = std.heap.c_allocator;
                try mismatched.put(keep, try keep.dupe(u8, module), .{ .path = try keep.dupe(u8, r.path), .reason = try keep.dupe(u8, r.reason), .changed = r.changed });
            },
        }
    }
    return result;
}

const Found = struct { path: []const u8, real: []const u8, given: bool };
const Folder = struct { real: []const u8, given: bool };

/// The folders that may be the root file's: the build gives most files by
/// their path from it. They are those that hold the most of these files, since
/// a `main.roc` alone is in many folders.
fn rootFolders(arena: std.mem.Allocator, modules: []const []const u8, found: []const std.ArrayList(Found), evidence: Evidence) ![]const Folder {
    var folders: std.StringArrayHashMapUnmanaged(bool) = .empty;
    for (modules, found) |module, files| {
        const path = (evidence.fileOf(module) orelse continue).path;
        if (path[0] == '<' or std.mem.startsWith(u8, path, "../")) continue;
        for (files.items) |file| if (endsPath(file.real, path) and file.real.len > path.len) {
            const e = try folders.getOrPut(arena, file.real[0 .. file.real.len - path.len - 1]);
            e.value_ptr.* = file.given or (e.found_existing and e.value_ptr.*);
        };
    }
    var best: std.ArrayList(Folder) = .empty;
    var most: usize = 0;
    for (folders.keys(), folders.values()) |real, given| {
        var held: usize = 0;
        for (evidence.files) |file| if (file.hasPath() and file.path[0] != '<') {
            const path = try std.fs.path.resolve(arena, &.{ real, file.path });
            if (std.Io.Dir.cwd().statFile(io(), path, .{})) |_| held += 1 else |_| {}
        };
        if (held < most) continue;
        if (held > most) best.clearRetainingCapacity();
        most = held;
        try best.append(arena, .{ .real = real, .given = given });
    }
    return best.items;
}

const Candidate = struct {
    path: []const u8,
    text: []const u8,
    /// Whether the file is where the build says that the module's is.
    placed: bool = false,
    /// Written after the executable was.
    newer: bool = false,
    /// Under a directory given with --source-dir. This settles which of
    /// several files that fit equally well is meant; it never makes one fit.
    given: bool = false,
};
const Choice = union(enum) { none, found: Source, refused: Refusal };

/// How well a file fits what the debug info says about its module.
const FileFit = struct {
    /// Functions the build has, and those the file declares over the line the
    /// build gives. Closures stand in for a module that has nothing else.
    functions: usize = 0,
    declared: usize = 0,
    /// Those the file declares, wherever.
    named: usize = 0,
    /// Lines the build has code on, and those that hold none in the file.
    lines: usize = 0,
    off: usize = 0,

    /// Half of the functions must be where the build has them: an older copy
    /// of the file has some of them, an unrelated file next to none.
    fn accepted(f: FileFit) bool {
        return f.declared > 0 and f.declared * 2 >= f.functions and f.off * 10 <= f.lines;
    }

    fn better(f: FileFit, than: FileFit) bool {
        if (f.accepted() != than.accepted()) return f.accepted();
        if (f.declared != than.declared) return f.declared > than.declared;
        if (f.off != than.off) return f.off < than.off;
        return f.named > than.named;
    }
};

/// What the build has of one module: the application's when the application
/// has a module of this name, else the platform's.
const Compiled = struct {
    functions: []const symbols.Function,
    /// Whether `functions` are closures, for want of anything else.
    closures: bool,
    lines: []const u32,

    fn of(arena: std.mem.Allocator, module: []const u8, evidence: Evidence) !Compiled {
        var kind: symbols.Kind = .platform;
        for (evidence.functions) |f| if (f.kind == .roc and std.mem.eql(u8, f.module, module)) {
            kind = .roc;
        };
        for (evidence.rows) |r| if (r.kind == .roc and std.mem.eql(u8, r.module, module)) {
            kind = .roc;
        };
        var functions: std.StringArrayHashMapUnmanaged(symbols.Function) = .empty;
        var closures: std.StringArrayHashMapUnmanaged(symbols.Function) = .empty;
        for (evidence.functions) |f| {
            if (f.kind != kind or !std.mem.eql(u8, f.module, module)) continue;
            const list = if (origins.isDeclarable(f.name)) &functions else if (f.decl_line != 0 and std.mem.indexOfScalar(u8, f.name, '#') != null) &closures else continue;
            try list.put(arena, f.name, f);
        }
        var lines: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        for (evidence.rows) |r| if (r.line != 0 and r.kind == kind and std.mem.eql(u8, r.module, module)) try lines.put(arena, r.line, {});
        const closures_only = functions.count() == 0;
        return .{ .functions = if (closures_only) closures.values() else functions.values(), .closures = closures_only, .lines = lines.keys() };
    }
};

fn lineOf(lines: []const []const u8, number: u32) []const u8 {
    return if (number == 0 or number > lines.len) "" else std.mem.trim(u8, lines[number - 1], " \t\r");
}

fn fileFit(arena: std.mem.Allocator, text: []const u8, compiled: Compiled) !FileFit {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    const declared = try origins.declaredIn(arena, text);
    var f: FileFit = .{ .functions = compiled.functions.len, .lines = compiled.lines.len };
    for (compiled.functions) |function| {
        if (compiled.closures) {
            // Its arguments are on the line the build gives or just above.
            const at = function.decl_line;
            if (std.mem.indexOfScalar(u8, lineOf(lines.items, at), '|') != null or std.mem.indexOfScalar(u8, lineOf(lines.items, at -| 1), '|') != null) f.declared += 1;
            continue;
        }
        // A function that exists only inlined may have no line of its own;
        // then some line of the module's code must be its.
        const placed = if (function.decl_line != 0) origins.declares(&declared, function.name, function.decl_line) else for (compiled.lines) |line| {
            if (origins.declares(&declared, function.name, line)) break true;
        } else false;
        if (placed) f.declared += 1;
        if (declared.contains(origins.bareName(function.name))) f.named += 1;
    }
    for (compiled.lines) |number| {
        const line = lineOf(lines.items, number);
        if (line.len == 0 or line[0] == '#') f.off += 1;
    }
    return f;
}

/// Whether two files read the same wherever the build has code.
fn sameWhereCompiled(arena: std.mem.Allocator, a: []const u8, b: []const u8, compiled: Compiled) !bool {
    var texts: [2]std.ArrayList([]const u8) = .{ .empty, .empty };
    for ([_][]const u8{ a, b }, &texts) |text, *lines| {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| try lines.append(arena, line);
    }
    for (compiled.lines) |n| if (!std.mem.eql(u8, lineOf(texts[0].items, n), lineOf(texts[1].items, n))) return false;
    return true;
}

fn endsPath(path: []const u8, end: []const u8) bool {
    if (path.len < end.len) return false;
    for (path[path.len - end.len ..], end) |a, b| if (a != b and !(a == '\\' and b == '/')) return false;
    return path.len == end.len or path[path.len - end.len - 1] == '/' or path[path.len - end.len - 1] == '\\';
}

/// The source of a module whose file the build describes. With a checksum it
/// is the file that has it, and no other. Without one it is a file at the
/// path the build gives which also declares what the build has; that does not
/// show whether it is the version that was compiled. Where the build does not say
/// where the file is, only a checksum finds it.
fn chooseByFile(arena: std.mem.Allocator, module: []const u8, file: source_files.File, candidates: []const Candidate, evidence: Evidence) !Choice {
    var at_path: std.ArrayList(Candidate) = .empty;
    for (candidates) |c| if (c.placed) try at_path.append(arena, c);
    if (file.md5) |md5| {
        for ([_][]const Candidate{ at_path.items, candidates }) |list| for (list) |c| {
            if (std.mem.eql(u8, &source_files.digestOf(c.text), &md5)) return .{ .found = .{ .path = c.path, .text = c.text, .verified = true } };
        };
    }
    const choice = try chooseSource(arena, module, at_path.items, evidence);
    if (choice != .found) return choice;
    if (file.md5 != null) return .{ .refused = .{ .path = choice.found.path, .changed = true, .reason = "This file is not the version that was built: its checksum differs. Rebuild and record again to see the lines that ran." } };
    return .{ .found = .{ .path = choice.found.path, .text = choice.found.text, .verified = false } };
}

fn chooseSource(arena: std.mem.Allocator, module: []const u8, candidates: []const Candidate, evidence: Evidence) !Choice {
    if (candidates.len == 0) return .none;
    const compiled: Compiled = try .of(arena, module, evidence);
    var best: usize = 0;
    var fits: std.ArrayList(FileFit) = .empty;
    for (candidates, 0..) |c, i| {
        try fits.append(arena, try fileFit(arena, c.text, compiled));
        const unchanged = !c.newer and candidates[best].newer and !fits.items[best].better(fits.items[i]);
        const given = c.given and !candidates[best].given and c.newer == candidates[best].newer and !fits.items[best].better(fits.items[i]);
        if (fits.items[i].better(fits.items[best]) or unchanged or given) best = i;
    }
    const found = candidates[best];
    const f = fits.items[best];
    if (compiled.functions.len == 0) return .{ .refused = .{ .path = found.path, .reason = try std.fmt.allocPrint(arena, "The build has no function of `{s}` to check this file by, so it may be another module of the same name.", .{module}) } };
    // Edited since the build: its functions are there, their lines may not be.
    if (found.newer and (f.accepted() or f.named * 2 > f.functions)) return .{ .refused = .{ .path = found.path, .changed = true, .reason = "This file changed since the build. Rebuild and record again to see the lines that ran." } };
    if (f.declared == 0) return .{ .refused = .{ .path = found.path, .reason = if (compiled.closures)
        try std.fmt.allocPrint(arena, "This file has the name of `{s}` but none of the code the build has in that module, so it belongs to something else.", .{module})
    else
        try std.fmt.allocPrint(arena, "This file has the name of `{s}` but does not declare `{s}`{s}, which the build has in that module.", .{ module, origins.bareName(compiled.functions[0].name), if (compiled.functions.len > 1) " or any other function" else "" }) } };
    if (!f.accepted()) return .{ .refused = .{ .path = found.path, .reason = if (f.declared * 2 < f.functions)
        try std.fmt.allocPrint(arena, "This file is not the `{s}` that was built: {d} of its {d} functions are on other lines or missing.", .{ module, f.functions - f.declared, f.functions })
    else
        try std.fmt.allocPrint(arena, "This file is not the `{s}` that was built: {d} of the {d} lines the build has code on are blank or comments here.", .{ module, f.off, f.lines }) } };
    for (candidates, fits.items, 0..) |c, other, i| {
        if (i == best or (found.given and !c.given) or f.better(other) or other.better(f) or try sameWhereCompiled(arena, found.text, c.text, compiled)) continue;
        return .{ .refused = .{ .path = found.path, .reason = try std.fmt.allocPrint(arena, "This file and {s} fit the build equally well and differ. Name the directory of the right one with --source-dir.", .{c.path}) } };
    }
    return .{ .found = .{ .path = found.path, .text = found.text } };
}

/// `dir/name`, without a leading `./`.
fn joinDisplay(arena: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
    if (std.mem.eql(u8, dir, ".")) return arena.dupe(u8, name);
    return std.fs.path.join(arena, &.{ dir, name });
}

fn readSource(arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const path_z = arena.dupeSentinel(u8, path, 0) catch return null;
    const file = native.fopen(path_z.ptr, "rb") orelse return null;
    defer _ = std.c.fclose(file);
    var bytes: std.ArrayList(u8) = .empty;
    var chunk: [16384]u8 = undefined;
    while (true) {
        const n = std.c.fread(&chunk, 1, chunk.len, file);
        if (n == 0) break;
        bytes.appendSlice(arena, chunk[0..n]) catch return null;
        if (bytes.items.len > 4 * 1024 * 1024) return null;
    }
    return bytes.items;
}

fn testFunction(name: []const u8, module: []const u8, line: u32, kind: symbols.Kind) symbols.Function {
    return .{ .name = name, .module = module, .decl_line = line, .low_pc = 0, .high_pc = 0, .kind = kind };
}

test "a file is a module's source only when it declares what the build has" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A platform's `main` with a handful of rows, all on code in the example.
    const wrapper: Evidence = .{
        .functions = &.{ testFunction("run_for_host!", "main", 5, .platform), testFunction("main:6#1", "main", 6, .platform) },
        .rows = &.{ .{ .pc = 1, .module = "main", .line = 5, .kind = .platform }, .{ .pc = 2, .module = "main", .line = 6, .kind = .platform } },
    };
    const example: Candidate = .{ .path = "examples/cartTrace/main.roc", .text = "app [target] {}\nimport Cart\ntarget = Cart.trace({\n  name: \"cart\",\n  start: |x| x,\n  step: |x| x,\n})\n" };
    const own: Candidate = .{ .path = "platform/main.roc", .text = "platform \"\"\n\n# hosted\nrun_for_host! = |n|\n  match n {\n    0 => |x| x\n  }\n" };
    {
        const choice = try chooseSource(arena, "main", &.{example}, wrapper);
        try std.testing.expectEqualStrings(example.path, choice.refused.path);
        try std.testing.expect(!choice.refused.changed);
        try std.testing.expectEqualStrings("This file has the name of `main` but does not declare `run_for_host!`, which the build has in that module.", choice.refused.reason);
    }
    // The right one wins in any order.
    try std.testing.expectEqualStrings(own.path, (try chooseSource(arena, "main", &.{ example, own }, wrapper)).found.path);
    try std.testing.expectEqualStrings(own.path, (try chooseSource(arena, "main", &.{ own, example }, wrapper)).found.path);

    // The app's functions choose the app's file when the platform has the name.
    const both: Evidence = .{ .functions = &.{ testFunction("run_for_host!", "main", 5, .platform), testFunction("trace_all", "main", 2, .roc) }, .rows = wrapper.rows };
    const app: Candidate = .{ .path = "main.roc", .text = "app [target] {}\ntrace_all = |x| x\n" };
    try std.testing.expectEqualStrings("main.roc", (try chooseSource(arena, "main", &.{ own, app }, both)).found.path);

    // A function known only by the lines of its code.
    const inlined: Evidence = .{ .functions = &.{testFunction("trace_all", "main", 0, .roc)}, .rows = &.{.{ .pc = 1, .module = "main", .line = 2 }} };
    try std.testing.expectEqualStrings("main.roc", (try chooseSource(arena, "main", &.{ example, app }, inlined)).found.path);

    // Nothing to check a file by.
    const nameless: Evidence = .{ .rows = &.{.{ .pc = 1, .module = "main", .line = 3 }} };
    try std.testing.expect((try chooseSource(arena, "main", &.{app}, nameless)) == .refused);
    try std.testing.expect((try chooseSource(arena, "main", &.{}, nameless)) == .none);
}

test "a checksum or a path says which file is the source" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "Term := [].{\n  mix = |q| q\n}\n";
    const evidence: Evidence = .{
        .functions = &.{testFunction("Term.mix", "platform Term", 2, .platform)},
        .rows = &.{.{ .pc = 1, .module = "platform Term", .line = 2, .kind = .platform }},
    };
    // The application's file fits the build as well as the platform's does.
    const app: Candidate = .{ .path = "Term.roc", .text = text };
    const own: Candidate = .{ .path = "../platform/Term.roc", .placed = true, .text = text ++ "# the platform's\n" };
    var file: source_files.File = .init("../platform/Term.roc", source_files.digestOf(own.text));
    for ([_][]const Candidate{ &.{ app, own }, &.{ own, app } }) |candidates| {
        const found = (try chooseByFile(arena, "platform Term", file, candidates, evidence)).found;
        try std.testing.expectEqualStrings(own.path, found.path);
        try std.testing.expectEqual(true, found.verified);
    }
    // The compiled text is enough, wherever it is now.
    try std.testing.expectEqual(true, (try chooseByFile(arena, "platform Term", file, &.{.{ .path = "old/Term.roc", .text = own.text }}, evidence)).found.verified);
    // Another version of it, although it declares all that the build has.
    var edited = own;
    edited.text = text ++ "# edited\n";
    const refused = (try chooseByFile(arena, "platform Term", file, &.{ app, edited }, evidence)).refused;
    try std.testing.expectEqualStrings(own.path, refused.path);
    try std.testing.expect(refused.changed and std.mem.indexOf(u8, refused.reason, "checksum") != null);
    // Another file of the name says nothing about this one.
    try std.testing.expect((try chooseByFile(arena, "platform Term", file, &.{app}, evidence)) == .none);
    // By the path alone, and only while the file fits.
    file.md5 = null;
    const by_path = (try chooseByFile(arena, "platform Term", file, &.{ app, edited }, evidence)).found;
    try std.testing.expectEqualStrings(own.path, by_path.path);
    try std.testing.expectEqual(false, by_path.verified);
    edited.text = "Term := [].{\n  other = |q| q\n}\n";
    try std.testing.expect((try chooseByFile(arena, "platform Term", file, &.{edited}, evidence)) == .refused);
    try std.testing.expect(!endsPath("/work/xplatform/Term.roc", "platform/Term.roc"));
    try std.testing.expect(endsPath("C:\\work\\platform\\Term.roc", "platform/Term.roc"));

    var located: SourceMap = .empty;
    try std.testing.expectEqual(null, try unverifiedNote(arena, &located));
    try located.put(arena, "main", .{ .path = "main.roc", .text = "", .verified = true });
    try located.put(arena, "Term", by_path);
    try std.testing.expect(std.mem.endsWith(u8, (try unverifiedNote(arena, &located)).?, "states no checksums: Term"));
}

test "an executable's own sources are found, and an edited one is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const folder = symbols.TwoSides.folder;
    const modules = [_][]const u8{ "main", "Text", "platform main", "platform Text" };
    const paths = [_][]const u8{ "main.roc", "Text.roc", "platform/main.roc", "platform/Text.roc" };
    for ([_]struct { []const u8, bool }{ .{ "paths-checksums.elf", true }, .{ "paths-checksums.exe", true }, .{ "paths.macho", false }, .{ "paths-dev.elf", false } }) |program_of| {
        errdefer std.debug.print("in {s}\n", .{program_of[0]});
        var program = try symbols.TwoSides.open(arena, program_of[0]);
        defer program.symbolizer.deinit();
        const evidence: Evidence = .of(&program.symbolizer);
        const located = try locateSources(arena, &.{folder}, "", &modules, evidence);
        for (modules, paths) |module, path| {
            const source = located.get(module) orelse return error.SourceNotFound;
            try std.testing.expect(endsPath(source.path, path));
            try std.testing.expectEqualStrings(try std.Io.Dir.cwd().readFileAlloc(io(), try std.fs.path.join(arena, &.{ folder, path }), arena, .limited(1 << 16)), source.text);
            try std.testing.expectEqual(program_of[1], source.verified);
        }
        // An edit that keeps every function on its line shows only in the
        // checksum.
        const text = located.get("platform Text").?.text;
        const edited: Candidate = .{ .path = "Text.roc", .placed = true, .text = try std.mem.replaceOwned(u8, arena, text, "13", "14") };
        const choice = try chooseByFile(arena, "platform Text", evidence.fileOf("platform Text").?, &.{edited}, evidence);
        try std.testing.expect(if (program_of[1]) choice == .refused and choice.refused.changed else choice.found.verified == false);
    }
}

test "copies of a source are told apart, or refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const evidence: Evidence = .{
        .functions = &.{ testFunction("Queue.push", "Queue", 2, .roc), testFunction("Queue.pop", "Queue", 3, .roc) },
        .rows = &.{ .{ .pc = 1, .module = "Queue", .line = 2 }, .{ .pc = 2, .module = "Queue", .line = 3 } },
    };
    const built = "Queue := [].{\n  push = |q| q\n  pop = |q| q\n}\n";
    const a: Candidate = .{ .path = "a/Queue.roc", .text = built };
    // Same code, other comments: either will do.
    const commented: Candidate = .{ .path = "b/Queue.roc", .text = built ++ "# more\n" };
    try std.testing.expectEqualStrings("a/Queue.roc", (try chooseSource(arena, "Queue", &.{ a, commented }, evidence)).found.path);
    // Another body on a line that ran.
    const other: Candidate = .{ .path = "c/Queue.roc", .text = "Queue := [].{\n  push = |q| q.rest\n  pop = |q| q\n}\n" };
    const tie = (try chooseSource(arena, "Queue", &.{ a, other }, evidence)).refused;
    try std.testing.expect(std.mem.indexOf(u8, tie.reason, "c/Queue.roc fit the build equally well and differ") != null);
    // --source-dir settles it, but does not make a file fit.
    var given = other;
    given.given = true;
    try std.testing.expectEqualStrings("c/Queue.roc", (try chooseSource(arena, "Queue", &.{ a, given }, evidence)).found.path);
    try std.testing.expectEqualStrings("c/Queue.roc", (try chooseSource(arena, "Queue", &.{ given, a }, evidence)).found.path);
    given.text = "Queue := [].{\n  size = |q| q\n}\n";
    try std.testing.expectEqualStrings("a/Queue.roc", (try chooseSource(arena, "Queue", &.{ given, a }, evidence)).found.path);
    // Edited since the build, whether or not its lines moved.
    for ([_][]const u8{ built, "# note\n# note\n# note\n" ++ built }) |text| {
        const edited = (try chooseSource(arena, "Queue", &.{.{ .path = "a/Queue.roc", .text = text, .newer = true }}, evidence)).refused;
        try std.testing.expect(edited.changed);
        try std.testing.expect(std.mem.indexOf(u8, edited.reason, "changed since the build") != null);
    }
    // A version with other lines.
    const moved = (try chooseSource(arena, "Queue", &.{.{ .path = "old/Queue.roc", .text = "#\n#\n" ++ built }}, evidence)).refused;
    try std.testing.expect(!moved.changed);
}
