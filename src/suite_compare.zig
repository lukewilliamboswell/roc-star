//! What one recording of a suite checks less than an earlier one:
//! `report NEW --against=OLD`.
//!
//! A loss needs a fact in both recordings. Where one of them does not hold it,
//! or where chance or the speed of the machine decides it, the difference is
//! `not_compared`, with the reason. What NEW did not run is `left_out`: that is
//! neither a loss nor a pass.
const std = @import("std");
const db = @import("report_db.zig");
const suite = @import("suite_command.zig");
const agent = @import("perf/agent.zig");
const budget = @import("perf/budget.zig");
const commands = @import("commands.zig");
const growth_limit = @import("perf/growth_limit.zig");
const hasColumn = @import("recorded_commands.zig").hasColumn;

const Allocator = std.mem.Allocator;
const Cell = ?[]const u8;
const Row = []const Cell;

/// The shape of the JSON output.
pub const schema = "roc-star-compare/1";

/// Which difference this is. The names are part of the JSON output.
pub const Code = enum {
    target_presence,
    target_not_checked,
    target_verdict,
    target_failed,
    target_renamed,
    target_maybe_renamed,
    example_presence,
    goal_presence,
    goal_required,
    rule_presence,
    rule_verdict,
    assumption_presence,
    trace_rule_presence,
    search_extent,
    search_depth,
    search_states,
    search_method,
    claim_presence,
    claim_question,
    claim_verdict,
    claim_certificate,
    claim_range,
    claim_input_bits,
    claim_premise_check,
    claim_expected_answer,
    claim_answers,
    mutant_presence,
    mutant_verdict,
    case_presence,
    limit_presence,
    limit_value,
    limit_judged,
    baseline_presence,
    baseline_value,
    campaign_presence,
    campaign_inputs,
    input_size,
};

pub const Difference = struct {
    target: []const u8,
    kind: []const u8,
    code: Code,
    /// What differs, as the subject of a sentence.
    what: []const u8,
    /// Its value in each recording. Null in one of them: it is not there.
    old: Cell = null,
    new: Cell = null,
    /// Why it was not compared, or why nothing is known.
    why: Cell = null,

    fn sentence(d: Difference, a: Allocator) ![]const u8 {
        const said = if (d.old == null and d.new == null)
            try print(a, "{s}", .{d.what})
        else if (d.new == null)
            try print(a, "{s} is gone", .{d.what})
        else if (d.old == null)
            try print(a, "{s} is new", .{d.what})
        else
            try print(a, "{s} is {s}, was {s}", .{ d.what, d.new.?, d.old.? });
        return if (d.why) |why| print(a, "{s}: {s}", .{ said, why }) else said;
    }
};

const Section = enum { losses, left_out, gains, changed, renamed, not_compared };
const Differences = std.ArrayList(Difference);

pub const Options = struct {
    json: bool = false,
    /// Only the target of this name.
    target: ?[]const u8 = null,
    fail_on_loss: bool = false,
};

pub const Result = struct { text: []const u8, exit: u8 };

const Standing = enum {
    none,
    open,
    bounded,
    passed,
    failed,

    /// How much a verdict decides. A failure decides as much as a pass.
    fn rank(s: Standing) u8 {
        return switch (s) {
            .none => 0,
            .open => 1,
            .bounded => 2,
            .passed, .failed => 3,
        };
    }

    fn word(s: Standing) []const u8 {
        return switch (s) {
            .none => "not checked",
            .open => "inconclusive",
            .bounded => "passed within a bound",
            .passed => "passed",
            .failed => "failed",
        };
    }
};

const Target = struct {
    id: i64,
    name: []const u8,
    kind: []const u8,
    standing: Standing,
    /// The suite ended, or is still running, before this target was judged.
    unfinished: bool,
    checks_nothing: bool,
    /// Why it failed or was not judged.
    reason: Cell,
    config: Cell,
    budgets: Cell,
    /// The names of what it checks and its limits, to recognise a target that
    /// has another name. Empty when it has nothing of the kind.
    contents: []const u8 = "",
};

const Recording = struct {
    a: Allocator,
    database: db.Database,
    path: []const u8,
    status: []const u8,
    writer_gone: ?bool,
    started: []const u8,
    git_rev: Cell,
    binary: Cell,
    /// The options of the suite, sorted, without where the results go.
    options: []const []const u8,
    /// What decides whether two measurements can be compared.
    machine: Row,
    targets: []Target,
    /// Null when the recording does not say what else the program checks.
    declared: ?[]const [2][]const u8,
    records_budgets: bool,
    records_ranges: bool,

    fn open(a: Allocator, database: db.Database, path: []const u8) !Recording {
        var self: Recording = .{
            .a = a,
            .database = database,
            .path = path,
            .status = undefined,
            .writer_gone = try database.writerGone(),
            .started = undefined,
            .git_rev = null,
            .binary = null,
            .options = undefined,
            .machine = undefined,
            .targets = undefined,
            .declared = null,
            .records_budgets = try hasColumn(database, "targets", "budgets_json"),
            .records_ranges = try hasColumn(database, "solve_claims", "ranges_json"),
        };
        if (!std.mem.eql(u8, (try self.rows("SELECT schema_version FROM run_meta WHERE id=1", null))[0][0] orelse "", db.schema_version)) return error.CannotCompareSchema;
        // 0.9 has the same version, but not all that is read here.
        if (!try hasColumn(database, "model_runs", "por_mode")) return error.CannotCompareSchema;
        const meta = (try self.rows("SELECT status,started_at_utc,git_rev,binary_sha256,command FROM run_meta WHERE id=1", null))[0];
        self.status = meta[0] orelse "unknown";
        self.started = meta[1] orelse "";
        self.git_rev = meta[2];
        self.binary = meta[3];
        self.options = try optionsOf(a, meta[4] orelse "");
        self.machine = (try self.rows("SELECT os,arch,abi,cpu_model,headline_metric,counter_backend,counter_scope,instrumented FROM run_meta WHERE id=1", null))[0];
        if (try hasColumn(database, "run_meta", "declared_targets_json")) {
            if ((try self.rows("SELECT declared_targets_json FROM run_meta WHERE id=1", null))[0][0]) |text| {
                self.declared = std.json.parseFromSliceLeaky([]const [2][]const u8, a, text, .{}) catch null;
            }
        }
        const caps = try suite.detectSchema(database);
        // A profile measures and checks nothing.
        const found = try self.rows("SELECT target_id,name,kind,status,summary_line,config_json FROM targets WHERE kind<>'profile' ORDER BY seq_order", null);
        self.targets = try a.alloc(Target, found.len);
        for (self.targets, found) |*target, row| {
            const id = try std.fmt.parseInt(i64, row[0].?, 10);
            const status = row[3].?;
            const stopped = try suite.stoppedBy(a, database, caps, id, status, row[4]);
            const standing: Standing = if (stopped != null) .none else if (is(status, "verified") or is(status, "improved")) .passed else if (is(status, "passed_bounded")) .bounded else if (is(status, "inconclusive")) .open else if (is(status, "finding")) .failed else .none;
            target.* = .{
                .id = id,
                .name = row[1].?,
                .kind = row[2].?,
                .standing = standing,
                .unfinished = is(status, "pending") or is(status, "running") or is(stopped orelse "", "interrupted"),
                .checks_nothing = is(status, "nothing_to_check"),
                .reason = if (standing == .passed) null else try suite.failureReason(a, database, id) orelse (if (is(row[4] orelse "", status)) null else row[4]),
                .config = row[5],
                .budgets = if (self.records_budgets) (try self.rows("SELECT budgets_json FROM targets WHERE target_id=?1", id))[0][0] else null,
            };
            target.contents = try self.contentsOf(target.*);
        }
        return self;
    }

    fn rows(self: *const Recording, sql: [:0]const u8, id: ?i64) ![]const Row {
        const stmt = try self.database.prepare(sql);
        defer stmt.finalize();
        if (id) |value| try stmt.bindInt(1, value);
        var out: std.ArrayList(Row) = .empty;
        while (try stmt.step() == .row) {
            const row = try self.a.alloc(Cell, stmt.columns());
            for (row, 0..) |*cell, index| cell.* = try suite.colStrAny(self.a, stmt, index);
            try out.append(self.a, row);
        }
        return out.items;
    }

    fn find(self: *const Recording, name: []const u8, kind: []const u8) ?Target {
        for (self.targets) |t| if (is(t.name, name) and is(t.kind, kind)) return t;
        return null;
    }

    fn option(self: *const Recording, name: []const u8) ?[]const u8 {
        for (self.options) |given| if (std.mem.startsWith(u8, given, name)) return given;
        return null;
    }

    fn filtered(self: *const Recording) bool {
        return self.option("--only=") != null or self.option("--target=") != null;
    }

    fn uncheckedCount(self: *const Recording) usize {
        var count: usize = 0;
        for (self.targets) |t| count += @intFromBool(t.unfinished);
        return count;
    }

    /// Whether the program has this target. Null when the recording cannot say.
    fn declares(self: *const Recording, name: []const u8, kind: []const u8) ?bool {
        const all = self.declared orelse return if (self.filtered()) null else false;
        for (all) |known| if (is(known[0], name) and is(known[1], kind)) return true;
        return false;
    }

    fn contentsOf(self: *const Recording, target: Target) ![]const u8 {
        const named = try self.rows(
            \\SELECT 'example ' || e.name || ' ' || e.revision || ' ' || w.sha256 FROM fuzz_examples e JOIN witnesses w USING(witness_id) WHERE e.target_id=?1
            \\UNION SELECT 'goal ' || name FROM fuzz_goals WHERE target_id=?1
            \\UNION SELECT 'rule ' || rule_kind || ' ' || name FROM model_rules WHERE target_id=?1
            \\UNION SELECT 'claim ' || query_kind || ' ' || c.name FROM solve_claims c JOIN targets t USING(target_id) WHERE target_id=?1 AND c.name<>t.name
            \\UNION SELECT 'mutant ' || name FROM mutant_results WHERE target_id=?1
            \\UNION SELECT 'case ' || label FROM bench_cases WHERE target_id=?1 AND probe_seq=0
            \\UNION SELECT 'growth ' || max_growth_declared FROM bench_growth_fits WHERE target_id=?1 AND max_growth_declared IS NOT NULL
            \\ORDER BY 1
        , target.id);
        if (named.len == 0) return "";
        var out: std.ArrayList(u8) = .empty;
        for (named) |row| try out.print(self.a, "{s}\n", .{row[0].?});
        if (target.budgets) |budgets| try out.appendSlice(self.a, budgets);
        return out.items;
    }

    /// Whether no other target has these contents, so that they identify it.
    fn distinct(self: *const Recording, target: Target) bool {
        var count: usize = 0;
        for (self.targets) |other| count += @intFromBool(is(other.kind, target.kind) and is(other.contents, target.contents));
        return count == 1;
    }
};

/// One direction of the comparison: what `to` checks less than `from`. It runs
/// from OLD to NEW for the losses, and from NEW to OLD for the gains.
const Pass = struct {
    a: Allocator,
    from: *const Recording,
    to: *const Recording,
    gains: bool,
    same_run: bool,
    out: *std.EnumArray(Section, Differences),
    /// The name to show, which is always the one in NEW.
    shown: Target = undefined,

    fn put(self: *Pass, section: Section, code: Code, what: []const u8, from: Cell, to: Cell, why: Cell) !void {
        const place: Section = if (!self.gains) section else if (section == .losses) .gains else return;
        try self.out.getPtr(place).append(self.a, .{
            .target = self.shown.name,
            .kind = self.shown.kind,
            .code = code,
            .what = what,
            .old = if (self.gains) to else from,
            .new = if (self.gains) from else to,
            .why = why,
        });
    }

    fn loss(self: *Pass, code: Code, what: []const u8, from: Cell, to: Cell) !void {
        try self.put(.losses, code, what, from, to, null);
    }

    /// Less evidence for the same promise. When both runs are of one program
    /// with the same options, nobody changed what is checked. Nor did anybody
    /// when another release judged it by other rules.
    fn weaker(self: *Pass, code: Code, what: []const u8, from: Cell, to: Cell) !void {
        const why: Cell = if (self.same_run) chance else if (self.from.records_budgets != self.to.records_budgets) other_release else null;
        try self.put(if (why != null) .not_compared else .losses, code, what, from, to, why);
    }

    const other_release = "one recording was made by an earlier release of roc-star, which did not judge by the same rules";
    const chance = "both runs are of the same program with the same options, so chance or the speed of the machine made the difference";

    fn run(self: *Pass) !void {
        for (self.from.targets) |from| {
            self.shown = from;
            if (self.to.find(from.name, from.kind)) |to| {
                try self.compareTarget(from, to);
                continue;
            }
            if (self.to.declares(from.name, from.kind)) |declared| {
                if (declared) {
                    if (from.standing != .none) try self.put(.left_out, .target_not_checked, "NEW did not run it", null, null, null);
                    continue;
                }
            } else {
                if (from.standing != .none) try self.put(.left_out, .target_not_checked, "NEW did not run it, and does not say whether the program still has it", null, null, null);
                continue;
            }
            try self.missing(from);
        }
    }

    fn missing(self: *Pass, from: Target) !void {
        var candidate: ?Target = null;
        if (from.contents.len > 0) for (self.to.targets) |to| {
            if (is(to.kind, from.kind) and is(to.contents, from.contents) and self.from.find(to.name, to.kind) == null) candidate = to;
        };
        const to = candidate orelse return self.loss(.target_presence, "the target", from.kind, null);
        // Sizes alone say little about what a benchmark measures.
        const certain = self.from.distinct(from) and self.to.distinct(to) and !std.mem.startsWith(u8, from.kind, "bench_");
        if (!certain) return self.put(.not_compared, .target_maybe_renamed, "the target", from.kind, null, try print(self.a, "NEW has `{s}` with the same contents, so this one may have been renamed", .{to.name}));
        if (!self.gains) {
            self.shown = to;
            try self.put(.renamed, .target_renamed, "the name", try quoted(self.a, from.name), try quoted(self.a, to.name), null);
        }
        try self.compareTarget(from, to);
    }

    fn compareTarget(self: *Pass, from: Target, to: Target) !void {
        const a = self.a;
        self.shown = if (self.gains) from else to;
        if (from.standing == .none) return;
        if (to.standing == .none) {
            const why = to.reason orelse if (to.unfinished) "the suite ended before it" else "the recording does not say why";
            if (to.unfinished or self.same_run) return self.put(.left_out, .target_not_checked, "NEW did not check it", null, null, why);
            const now = try print(a, "not checked ({s})", .{why});
            // An earlier release called this a pass.
            return if (to.checks_nothing) self.weaker(.target_not_checked, "the verdict", from.standing.word(), now) else self.loss(.target_not_checked, "the verdict", from.standing.word(), now);
        }
        // After a model crash the supervisor recovers the trace, but the
        // worker never sent its rules. Neither recording can show a change.
        const crashed = try modelCrashed(self.to, to);
        if (!crashed and !try modelCrashed(self.from, from)) try self.declarations(from, to);
        if (to.standing == .failed) {
            if (from.standing != .failed) try self.put(.not_compared, .target_failed, "it fails in NEW", null, null, if (crashed) "the model crashed before it recorded its rules" else "how much it checked before that is not compared");
            return;
        }
        const before = self.sizes();
        if (from.standing != .failed) try self.evidence(from, to);
        const less = to.standing.rank() < from.standing.rank() and !(from.standing == .failed and to.standing == .bounded);
        // A part that is no longer decided says it better.
        if (!less or self.undecided(before)) return;
        const now = if (to.reason) |reason| try print(a, "{s} ({s})", .{ to.standing.word(), reason }) else to.standing.word();
        if (std.mem.startsWith(u8, to.kind, "bench_") and !self.sameMachine()) return self.put(.not_compared, .target_verdict, "the verdict", from.standing.word(), now, other_machine);
        try self.weaker(.target_verdict, "the verdict", from.standing.word(), now);
    }

    fn sizes(self: *Pass) [2]usize {
        return .{ self.out.get(if (self.gains) .gains else .losses).items.len, self.out.get(.not_compared).items.len };
    }

    fn undecided(self: *Pass, before: [2]usize) bool {
        for ([2]Section{ if (self.gains) .gains else .losses, .not_compared }, before) |section, start| {
            for (self.out.get(section).items[start..]) |d| switch (d.code) {
                .claim_verdict, .mutant_verdict, .search_extent, .limit_judged => return true,
                else => {},
            };
        }
        return false;
    }

    fn modelCrashed(recording: *const Recording, target: Target) !bool {
        if (target.standing != .failed or !is(target.kind, "model_explore")) return false;
        return (try recording.rows("SELECT 1 FROM model_runs WHERE target_id=?1 AND verdict='Crashed'", target.id)).len > 0;
    }

    /// What the target declares. A target that fails declares it too.
    fn declarations(self: *Pass, from: Target, to: Target) !void {
        const a = self.a;
        if (is(from.kind, "fuzz")) {
            try self.presence(.example_presence, "example", "SELECT name,NULL FROM fuzz_examples WHERE target_id=?1 ORDER BY example_id", from, to);
            try self.presence(.goal_presence, "goal", "SELECT name,NULL FROM fuzz_goals WHERE target_id=?1 ORDER BY goal_id", from, to);
            const goals = "SELECT name,required FROM fuzz_goals WHERE target_id=?1 ORDER BY goal_id";
            const now = try self.to.rows(goals, to.id);
            for (try self.from.rows(goals, from.id)) |goal| {
                const other = lookup(now, goal[0].?) orelse continue;
                if (is(goal[1].?, "1") and is(other[1].?, "0")) try self.loss(.goal_required, try print(a, "goal `{s}`", .{goal[0].?}), "required", "not required");
            }
            try self.limits(from, to);
        } else if (is(from.kind, "model_explore")) {
            try self.rules(from, to);
        } else if (is(from.kind, "solve")) {
            try self.presence(.claim_presence, "claim", claims_named, from, to);
        } else if (isMutants(from.kind)) {
            // Without a baseline that passes no mutant is tried.
            const ready = try self.to.rows("SELECT 1 FROM mutant_summaries WHERE target_id=?1 AND baseline_ok=1", to.id);
            if (ready.len > 0) try self.presence(.mutant_presence, "mutant", "SELECT name,NULL FROM mutant_results WHERE target_id=?1 ORDER BY slot", from, to);
        } else {
            try self.presence(.case_presence, "case", "SELECT DISTINCT label,NULL FROM bench_cases WHERE target_id=?1 AND probe_seq=0 ORDER BY case_index", from, to);
        }
    }

    /// The rows of `from` that `to` lacks. The first column is what two rows
    /// have in common; the second is shown behind it.
    fn presence(self: *Pass, code: Code, noun: []const u8, sql: [:0]const u8, from: Target, to: Target) !void {
        const now = try self.to.rows(sql, to.id);
        for (try self.from.rows(sql, from.id)) |row| {
            if (lookup(now, row[0].?) != null) continue;
            try self.loss(code, try print(self.a, "{s} `{s}`", .{ noun, row[0].? }), "declared", null);
        }
    }

    fn rules(self: *Pass, from: Target, to: Target) !void {
        const a = self.a;
        const sql = "SELECT rule_kind || ' ' || name || ' ' || row_number() OVER (PARTITION BY rule_kind,name ORDER BY rule_id),name,rule_kind FROM model_rules WHERE target_id=?1 ORDER BY rule_id";
        const was = try self.from.rows(sql, from.id);
        const now = try self.to.rows(sql, to.id);
        for (was) |rule| {
            if (isAssumption(rule[2].?) or lookup(now, rule[0].?) != null) continue;
            const goal = std.mem.endsWith(u8, rule[2].?, "sometimes");
            try self.loss(if (goal) .goal_presence else .rule_presence, try print(a, "{s} `{s}` ({s})", .{ if (goal) "goal" else "rule", rule[1].?, rule[2].? }), "declared", null);
        }
        // A rule that assumes something makes every other rule say less.
        for (now) |rule| {
            if (!isAssumption(rule[2].?) or lookup(was, rule[0].?) != null) continue;
            try self.loss(.assumption_presence, try print(a, "assumption `{s}` ({s})", .{ rule[1].?, rule[2].? }), null, "declared");
        }
    }

    fn limits(self: *Pass, from: Target, to: Target) !void {
        const a = self.a;
        const was = try limitsOf(a, self.from, from);
        const now = try limitsOf(a, self.to, to);
        var per_byte = [2]bool{ false, false };
        for (was) |limit| per_byte[0] = per_byte[0] or std.mem.endsWith(u8, limit.flag, "-per-byte");
        for (now) |limit| per_byte[1] = per_byte[1] or std.mem.endsWith(u8, limit.flag, "-per-byte");
        for (was) |limit| {
            const what = try print(a, "the limit `{s}`", .{limit.flag});
            const floor = is(limit.flag, "--per-byte-floor");
            if (floor and !(per_byte[0] and per_byte[1])) continue;
            const other = for (now) |candidate| {
                if (is(candidate.flag, limit.flag)) break candidate;
            } else {
                // The command line replaces a budget of the program, and a
                // recording of 0.11 does not hold those.
                if (is(limit.flag, "--memory-limit")) continue;
                if (to.budgets == null) try self.put(.not_compared, .limit_presence, what, limit.text, null, "NEW does not record the budgets that the program declares, and one of them may set it") else try self.loss(.limit_presence, what, limit.text, null);
                continue;
            };
            if (other.value > limit.value) try self.loss(.limit_value, what, limit.text, other.text);
        }
    }

    fn evidence(self: *Pass, from: Target, to: Target) !void {
        if (is(from.kind, "fuzz")) {
            try self.campaign(from, to);
            try self.traceRules(from, to);
            try self.baselines(from, to);
        } else if (is(from.kind, "model_explore")) {
            try self.search(from, to);
            try self.claims(from, to);
        } else if (is(from.kind, "solve")) {
            try self.claims(from, to);
        } else if (isMutants(from.kind)) {
            try self.mutants(from, to);
        } else try self.growth(from, to);
    }

    fn search(self: *Pass, from: Target, to: Target) !void {
        const a = self.a;
        const sql = "SELECT mode,extent,bounded_reason,depth_limit,max_depth_reached,total_states,verify_mode,dedup_mode,por_mode FROM model_runs WHERE target_id=?1";
        const was = one(try self.from.rows(sql, from.id)) orelse return;
        const now = one(try self.to.rows(sql, to.id)) orelse return;
        if (!same(was[0], now[0])) return self.put(.not_compared, .search_method, "the way it is searched", was[0], now[0], "the two do not cover the same things");
        if (is(was[6] orelse "", "EveryStep") and is(now[6] orelse "", "NewStates")) try self.loss(.search_method, "which steps are checked", "every step", "only steps to a new state");
        // The target's verdict already says that one covered every state and
        // the other did not.
        if (to.standing.rank() == from.standing.rank()) try self.ruleVerdicts(from, to);
        const symbolic = std.mem.startsWith(u8, was[0] orelse "", "symbolic_");
        if (is(was[1] orelse "", "Exhausted") and is(now[1] orelse "", "Bounded")) {
            const stopped = if (now[2]) |limit| try print(a, "ended at the bound `{s}`", .{limit}) else "ended at its bound";
            return self.loss(.search_extent, "the search", "complete", stopped);
        }
        const bounded = [2]bool{ is(was[1] orelse "", "Bounded"), is(now[1] orelse "", "Bounded") };
        if (bounded[0] and bounded[1]) {
            const at: usize = if (symbolic) 3 else 4;
            const depth = [2]?f64{ number(was[at]), number(now[at]) };
            if (depth[0] != null and depth[1] != null and depth[1].? < depth[0].?) return self.loss(.search_depth, "the depth of the search", was[at], now[at]);
        }
        const states = [2]?f64{ number(was[5]), number(now[5]) };
        if (symbolic or states[0] == null or states[1] == null or states[0].? == states[1].?) return;
        if (!same(was[7], now[7]) or !same(was[8], now[8])) return;
        const what = "the number of states";
        // The limit on the number of states ended both.
        if (bounded[0] and bounded[1] and is(was[2] orelse "", "max_states") and is(now[2] orelse "", "max_states")) {
            if (states[1].? < states[0].?) try self.loss(.search_states, try print(a, "{s} at which the search stopped", .{what}), was[5], now[5]);
            return;
        }
        // The model or the code is another one, which is neither more nor less.
        if (bounded[0] == bounded[1]) try self.put(.changed, .search_states, what, was[5], now[5], null);
    }

    /// Rules that a search no longer decides although its verdict is the same,
    /// such as the goals that a symbolic check leaves out.
    fn ruleVerdicts(self: *Pass, from: Target, to: Target) !void {
        const sql = "SELECT rule_kind || ' ' || name || ' ' || row_number() OVER (PARTITION BY rule_kind,name ORDER BY rule_id),name,verdict FROM model_rules WHERE target_id=?1 ORDER BY rule_id";
        const now = try self.to.rows(sql, to.id);
        for (try self.from.rows(sql, from.id)) |rule| {
            const other = lookup(now, rule[0].?) orelse continue;
            if (!is(rule[2].?, "held") and !is(rule[2].?, "reached")) continue;
            for ([_][]const u8{ "bounded", "conditional", "unreached_bounded", "unchecked", "vacuous" }) |open| {
                if (is(other[2].?, open)) try self.weaker(.rule_verdict, try print(self.a, "`{s}`", .{rule[1].?}), rule[2], other[2]);
            }
        }
    }

    const claims_named = "SELECT CASE occurrence WHEN 1 THEN name ELSE name || ' (' || occurrence || ')' END,NULL FROM (SELECT claim_id,name,row_number() OVER (PARTITION BY name ORDER BY claim_id) AS occurrence FROM solve_claims WHERE target_id=?1) ORDER BY claim_id";

    fn claims(self: *Pass, from: Target, to: Target) !void {
        const a = self.a;
        const sql =
            \\SELECT CASE occurrence WHEN 1 THEN name ELSE name || ' (' || occurrence || ')' END,
            \\ query_kind,verdict,certified,input_bits,vacuity_status,expect_mode,exhausted,answers,claim_id
            \\FROM (SELECT *,json_extract(diagnostic_json,'$.exhausted') AS exhausted,json_extract(diagnostic_json,'$.assignment_count') AS answers,
            \\ row_number() OVER (PARTITION BY name ORDER BY claim_id) AS occurrence FROM solve_claims WHERE target_id=?1) ORDER BY claim_id
        ;
        const now = try self.to.rows(sql, to.id);
        for (try self.from.rows(sql, from.id)) |was| {
            const is_now = lookup(now, was[0].?) orelse continue;
            const what = try print(a, "claim `{s}`", .{was[0].?});
            if (!same(was[1], is_now[1])) {
                const proof = std.mem.startsWith(u8, was[1].?, "prove") and !std.mem.startsWith(u8, is_now[1].?, "prove");
                const words = [2][]const u8{ try quoted(a, was[1].?), try quoted(a, is_now[1].?) };
                if (proof) try self.loss(.claim_question, try print(a, "the question about {s}", .{what}), words[0], words[1]) else try self.put(.not_compared, .claim_question, try print(a, "the question about {s}", .{what}), words[0], words[1], "one form does not always say less than the other");
                continue;
            }
            if (decides(was[2].?) and !decides(is_now[2].?)) {
                try self.weaker(.claim_verdict, what, was[2], is_now[2]);
                continue;
            }
            if (is(was[3].?, "1") and is(is_now[3].?, "0") and same(was[2], is_now[2])) try self.loss(.claim_certificate, what, "certified", "not certified");
            try self.domain(what, was, is_now);
            const checked = [2]bool{ std.mem.startsWith(u8, was[5] orelse "", "checked_"), std.mem.startsWith(u8, is_now[5] orelse "", "checked_") };
            if (checked[0] and !checked[1] and !is(is_now[5] orelse "not_applicable", "not_applicable")) try self.loss(.claim_premise_check, try print(a, "whether the premise of {s} can hold", .{what}), "checked", "not checked");
            const asked = [2]bool{ !is(was[6] orelse "Either", "Either"), !is(is_now[6] orelse "Either", "Either") };
            if (asked[0] and !asked[1]) try self.loss(.claim_expected_answer, try print(a, "the answer that {s} expects", .{what}), was[6], "any");
            if (was[7] != null and is_now[7] != null) {
                const whole = [2]bool{ is(was[7].?, "1"), is(is_now[7].?, "1") };
                const listed = [2]f64{ number(was[8]) orelse 0, number(is_now[8]) orelse 0 };
                if (whole[0] and !whole[1] or !whole[0] and !whole[1] and listed[1] < listed[0]) {
                    const words = [2][]const u8{
                        try print(a, "{s}{s}", .{ if (whole[0]) "all " else "the first ", was[8] orelse "?" }),
                        try print(a, "{s}{s}", .{ if (whole[1]) "all " else "the first ", is_now[8] orelse "?" }),
                    };
                    try self.loss(.claim_answers, try print(a, "the list of answers to {s}", .{what}), words[0], words[1]);
                }
            }
        }
    }

    /// The values that a claim is about.
    fn domain(self: *Pass, what: []const u8, was: Row, now: Row) !void {
        const a = self.a;
        const sql = "SELECT ranges_json FROM solve_claims WHERE claim_id=?1";
        const texts = [2]Cell{
            if (self.from.records_ranges) (try self.from.rows(sql, try std.fmt.parseInt(i64, was[9].?, 10)))[0][0] else null,
            if (self.to.records_ranges) (try self.to.rows(sql, try std.fmt.parseInt(i64, now[9].?, 10)))[0][0] else null,
        };
        if (texts[0] != null and texts[1] != null) {
            const Ranges = []const [2][]const u8;
            const ranges_was = try std.json.parseFromSliceLeaky(Ranges, a, texts[0].?, .{});
            const ranges_now = try std.json.parseFromSliceLeaky(Ranges, a, texts[1].?, .{});
            if (ranges_was.len == ranges_now.len) {
                for (ranges_was, ranges_now, 1..) |x, y, index| {
                    if (is(x[0], y[0]) and is(x[1], y[1])) continue;
                    const low = [2]u64{ try std.fmt.parseInt(u64, x[0], 10), try std.fmt.parseInt(u64, y[0], 10) };
                    const high = [2]u64{ try std.fmt.parseInt(u64, x[1], 10), try std.fmt.parseInt(u64, y[1], 10) };
                    const name = try print(a, "the range of variable {d} of {s}", .{ index, what });
                    const words = [2][]const u8{ try print(a, "{s} to {s}", .{ x[0], x[1] }), try print(a, "{s} to {s}", .{ y[0], y[1] }) };
                    const narrower = low[1] >= low[0] and high[1] <= high[0];
                    const wider = low[1] <= low[0] and high[1] >= high[0];
                    if (narrower) try self.loss(.claim_range, name, words[0], words[1]) else if (!wider) try self.put(.changed, .claim_range, name, words[0], words[1], null);
                }
                return;
            }
        }
        const bits = [2]f64{ number(was[4]) orelse return, number(now[4]) orelse return };
        if (bits[1] < bits[0]) try self.loss(.claim_input_bits, try print(a, "the size of the input of {s}", .{what}), try print(a, "{s} bits", .{was[4].?}), try print(a, "{s} bits", .{now[4].?}));
    }

    fn mutants(self: *Pass, from: Target, to: Target) !void {
        const sql = "SELECT name,outcome FROM mutant_results WHERE target_id=?1 ORDER BY slot";
        const now = try self.to.rows(sql, to.id);
        for (try self.from.rows(sql, from.id)) |was| {
            const other = lookup(now, was[0].?) orelse continue;
            if (mutantDecided(was[1].?) and !mutantDecided(other[1].?)) try self.weaker(.mutant_verdict, try print(self.a, "mutant `{s}`", .{was[0].?}), was[1], other[1]);
        }
    }

    fn growth(self: *Pass, from: Target, to: Target) !void {
        const a = self.a;
        const sql = "SELECT max_growth_declared,min(max_growth_judged),max(CASE WHEN max_growth_judged=0 THEN unsettled_reason END) FROM bench_growth_fits WHERE target_id=?1 AND max_growth_declared IS NOT NULL GROUP BY max_growth_declared";
        const was = one(try self.from.rows(sql, from.id)) orelse return;
        const what = "the declared `max_growth`";
        const now = one(try self.to.rows(sql, to.id)) orelse {
            const fitted = one(try self.to.rows("SELECT 1 FROM bench_growth_fits WHERE target_id=?1", to.id)) != null;
            return if (fitted) self.loss(.limit_presence, what, was[0], null) else self.put(.not_compared, .limit_presence, what, was[0], "unknown", "NEW has too few sizes to fit a growth");
        };
        if (growthPower(now[0].?)) |power| if (growthPower(was[0].?)) |earlier| if (power > earlier) try self.loss(.limit_value, what, was[0], now[0]);
        if (is(was[1].?, "0") or !is(now[1].?, "0")) return;
        const words = if (now[2]) |why| try print(a, "not judged ({s})", .{why}) else "not judged";
        const why = if (!self.sameMachine()) other_machine else if (is(self.to.machine[4].?, "ns")) "it is judged on time, which differs from run to run" else return self.weaker(.limit_judged, what, "judged", words);
        try self.put(.not_compared, .limit_judged, what, "judged", words, why);
    }

    const other_machine = "the runs measured on different machines, or with different counters or builds";

    fn sameMachine(self: *const Pass) bool {
        for (self.from.machine, self.to.machine) |x, y| if (!same(x, y)) return false;
        return true;
    }

    fn campaign(self: *Pass, from: Target, to: Target) !void {
        const a = self.a;
        const was = try Campaign.of(self.from, from);
        const now = try Campaign.of(self.to, to);
        if (was.attempted == 0) return;
        const what = "the number of inputs that the search accepted";
        if (now.attempted == 0) {
            const why = if (is(self.to.machine[7] orelse "", "0")) "0 (built without `--fuzz`, so only the declared examples ran)" else "0 (no search ran)";
            return self.weaker(.campaign_presence, what, try print(a, "{d}", .{was.accepted}), why);
        }
        if (was.size != null or now.size != null) {
            const size = "the largest input that the search tries";
            if (was.size == null or now.size == null) {
                const words = [2]Cell{ if (was.size) |n| try print(a, "{d} bytes", .{n}) else "not set", if (now.size) |n| try print(a, "{d} bytes", .{n}) else "not set" };
                try self.put(.not_compared, .input_size, size, words[0], words[1], "the search chooses the size when `--max-input-size` is not given");
            } else if (now.size.? < was.size.?) try self.loss(.input_size, size, try print(a, "{d} bytes", .{was.size.?}), try print(a, "{d} bytes", .{now.size.?}));
        }
        if (now.accepted >= was.accepted) return;
        const words = [2][]const u8{ try was.words(a), try now.words(a) };
        if (now.seconds < was.seconds or now.runs < was.runs) return self.loss(.campaign_inputs, what, words[0], words[1]);
        // Two equal runs differ too, so only a large difference is worth a line.
        if (now.accepted < was.accepted / 2) try self.put(.not_compared, .campaign_inputs, what, words[0], words[1], "the limits of the search are not lower, so the number depends on the code and on the speed of the machine");
    }

    fn traceRules(self: *Pass, from: Target, to: Target) !void {
        const sql =
            \\SELECT r.region_name || char(0) || r.rule_kind || char(0) || r.arg_a || char(0) || coalesce(r.arg_b,r.expected_count,''),
            \\ r.region_name,r.rule_kind,r.arg_a,coalesce(r.arg_b,r.expected_count),e.name || ' ' || w.sha256
            \\FROM fuzz_trace_rules r JOIN fuzz_examples e USING(example_id) JOIN witnesses w ON w.witness_id=e.witness_id
            \\WHERE r.target_id=?1 AND r.scope_kind='example' ORDER BY r.rule_id
        ;
        const now = try self.to.rows(sql, to.id);
        const inputs = try self.to.rows("SELECT e.name || ' ' || w.sha256 FROM fuzz_examples e JOIN witnesses w USING(witness_id) WHERE e.target_id=?1", to.id);
        var said: std.StringHashMapUnmanaged(void) = .empty;
        for (try self.from.rows(sql, from.id)) |rule| {
            // Another input can take another path, past another rule.
            if (lookup(now, rule[0].?) != null or lookup(inputs, rule[5].?) == null) continue;
            if ((try said.getOrPut(self.a, rule[0].?)).found_existing) continue;
            const second = if (rule[4]) |text| try print(self.a, " {s}", .{text}) else "";
            try self.loss(.trace_rule_presence, try print(self.a, "trace rule `{s} {s}{s}` in region `{s}`", .{ rule[2].?, rule[3].?, second, rule[1].? }), "declared", null);
        }
    }

    fn baselines(self: *Pass, from: Target, to: Target) !void {
        const a = self.a;
        const sql =
            \\SELECT e.name || char(0) || r.name || char(0) || r.occurrence,e.name,r.name,r.baseline_allocs,r.baseline_reallocs,r.baseline_requested_bytes,r.baseline_peak_live_bytes
            \\FROM fuzz_regions r JOIN fuzz_examples e USING(example_id)
            \\WHERE r.target_id=?1 AND r.scope_kind='example' AND r.baseline_status IN ('matched','improved') ORDER BY r.region_id
        ;
        const was = try self.from.rows(sql, from.id);
        if (was.len == 0) return;
        const now = try self.to.rows(sql, to.id);
        const what = "the accepted allocation baseline";
        // Each system has a baseline of its own.
        const other_system = for (self.from.machine[0..3], self.to.machine[0..3]) |x, y| {
            if (!same(x, y)) break true;
        } else false;
        if (other_system) return self.put(.not_compared, .baseline_presence, what, null, null, "each system has a baseline of its own");
        if (now.len == 0) return self.loss(.baseline_presence, what, "accepted", null);
        for (was) |region| {
            const other = lookup(now, region[0].?) orelse continue;
            for ([_][]const u8{ "allocs", "reallocs", "requested_bytes", "peak_live_bytes" }, 3..) |name, index| {
                const values = [2]f64{ number(region[index]) orelse continue, number(other[index]) orelse continue };
                if (values[1] > values[0]) try self.loss(.baseline_value, try print(a, "the accepted `{s}` of region `{s}` in example `{s}`", .{ name, region[2].?, region[1].? }), region[index], other[index]);
            }
        }
    }
};

const Limit = struct { flag: []const u8, text: []const u8, value: f64 };

/// The limits that applied to each input of a property. An option of the run
/// replaces the budget that the program declares for the same quantity.
fn limitsOf(a: Allocator, recording: *const Recording, target: Target) ![]const Limit {
    var out: std.ArrayList(Limit) = .empty;
    // Omitting the option restores the default divisor for short inputs.
    try setLimit(a, &out, std.fmt.comptimePrint("--per-byte-floor={d}", .{budget.default_per_byte_floor}));
    if (target.budgets) |text| for (try std.json.parseFromSliceLeaky([]const []const u8, a, text, .{})) |option| try setLimit(a, &out, option);
    const config = try configOf(a, target);
    for (config.performance_options) |option| try setLimit(a, &out, option);
    if (config.exploration_options.len > 0) {
        const memory = "-rss_limit_mb=";
        const given: Cell = for (config.exploration_options) |option| {
            if (std.mem.startsWith(u8, option, memory)) break option[memory.len..];
        } else null;
        // The default is known for a recording of this release only.
        if (given orelse if (recording.records_budgets) try print(a, "{d}", .{@import("quality_runner.zig").default_memory_limit}) else null) |mb| {
            const value = try std.fmt.parseFloat(f64, mb);
            try out.append(a, .{ .flag = "--memory-limit", .text = if (value == 0) "none" else try print(a, "{s} MB", .{mb}), .value = if (value == 0) std.math.inf(f64) else value });
        }
    }
    return out.items;
}

fn setLimit(a: Allocator, out: *std.ArrayList(Limit), option: []const u8) !void {
    const growth = std.mem.startsWith(u8, option, "--max-growth=");
    if (!std.mem.startsWith(u8, option, "--max-") and !std.mem.startsWith(u8, option, "--per-byte-floor=") or std.mem.startsWith(u8, option, "--max-input-size=")) return;
    const at = std.mem.indexOfScalar(u8, option, if (growth) ':' else '=') orelse return;
    const raw = option[at + 1 ..];
    const text = if (is(option[0..at], "--per-byte-floor")) try print(a, "{d}", .{budget.parsePerByteFloor(raw) catch return}) else raw;
    const limit: Limit = .{ .flag = option[0..at], .text = text, .value = std.fmt.parseFloat(f64, text) catch return };
    for (out.items) |*other| if (is(other.flag, limit.flag)) {
        other.* = limit;
        return;
    };
    try out.append(a, limit);
}

const Config = struct { exploration_options: []const []const u8 = &.{}, performance_options: []const []const u8 = &.{} };

fn configOf(a: Allocator, target: Target) !Config {
    return std.json.parseFromSliceLeaky(Config, a, target.config orelse return .{}, .{ .ignore_unknown_fields = true });
}

const Campaign = struct {
    attempted: u64 = 0,
    accepted: u64 = 0,
    seconds: f64 = std.math.inf(f64),
    runs: f64 = std.math.inf(f64),
    size: ?u64 = null,

    fn of(recording: *const Recording, target: Target) !Campaign {
        var self: Campaign = .{};
        if (one(try recording.rows("SELECT attempted,accepted FROM fuzz_progress_ticks WHERE target_id=?1 ORDER BY tick_idx DESC LIMIT 1", target.id))) |tick| {
            self.attempted = try std.fmt.parseInt(u64, tick[0].?, 10);
            self.accepted = try std.fmt.parseInt(u64, tick[1].?, 10);
        }
        for ((try configOf(recording.a, target)).exploration_options) |option| {
            if (after(option, "-max_total_time=")) |text| self.seconds = try bound(text);
            if (after(option, "-runs=")) |text| self.runs = try std.fmt.parseFloat(f64, text);
            if (after(option, "-max_len=")) |text| self.size = try std.fmt.parseInt(u64, text, 10);
        }
        return self;
    }

    fn bound(text: []const u8) !f64 {
        const value = try std.fmt.parseFloat(f64, text);
        return if (value == 0) std.math.inf(f64) else value;
    }

    fn words(self: Campaign, a: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "{d} (limited to ", .{self.accepted});
        if (self.seconds < std.math.inf(f64)) try out.print(a, "{d} s", .{self.seconds});
        if (self.runs < std.math.inf(f64)) try out.print(a, "{s}{d} runs", .{ if (self.seconds < std.math.inf(f64)) " and " else "", self.runs });
        try out.appendSlice(a, ")");
        return out.items;
    }
};

/// The options in a recorded command line, which has no quotes. An option ends
/// where the next one begins.
fn optionsOf(a: Allocator, command: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitSequence(u8, command, " --");
    _ = parts.next();
    parts: while (parts.next()) |part| {
        for ([_][]const u8{ "db=", "serve", "port=", "no-open", "source-dir=" }) |place| if (std.mem.startsWith(u8, part, place)) continue :parts;
        try out.append(a, try print(a, "--{s}", .{part}));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return out.items;
}

fn sameRun(old: Recording, new: Recording) bool {
    if (old.binary == null or !same(old.binary, new.binary) or old.options.len != new.options.len) return false;
    for (old.options, new.options) |x, y| if (!is(x, y)) return false;
    return true;
}

/// Compare the recordings and render the result. The exit status is 0 unless
/// the caller asked for a failure.
pub fn compare(a: Allocator, new_db: db.Database, new_path: []const u8, old_db: db.Database, old_path: []const u8, exe: []const u8, options: Options) !Result {
    const new = try Recording.open(a, new_db, new_path);
    const old = try Recording.open(a, old_db, old_path);
    var out: std.EnumArray(Section, Differences) = .initFill(.empty);
    const same_run = sameRun(old, new);
    var losses: Pass = .{ .a = a, .from = &old, .to = &new, .gains = false, .same_run = same_run, .out = &out };
    try losses.run();
    var gains: Pass = .{ .a = a, .from = &new, .to = &old, .gains = true, .same_run = same_run, .out = &out };
    try gains.run();

    var compared: usize = 0;
    var neither: usize = 0;
    var known = false;
    for (new.targets) |target| {
        const wanted = options.target == null or is(options.target.?, target.name);
        known = known or wanted and options.target != null;
        const other = old.find(target.name, target.kind) orelse continue;
        compared += @intFromBool(wanted);
        neither += @intFromBool(wanted and target.standing == .none and other.standing == .none);
    }
    if (options.target) |wanted| {
        for (old.targets) |target| known = known or is(wanted, target.name);
        if (!known) return error.NoMatchingTargets;
        for (std.enums.values(Section)) |section| {
            var kept: Differences = .empty;
            for (out.get(section).items) |d| if (is(d.target, wanted) or d.code == .target_renamed and is(d.old.?, try quoted(a, wanted))) try kept.append(a, d);
            out.set(section, kept);
        }
    }
    // A target that OLD checked and NEW does not show is not known to be
    // checked, so asking for a failure must not end in a pass.
    var unshown = out.get(.left_out).items.len;
    for (out.get(.not_compared).items) |d| unshown += @intFromBool(d.code == .target_maybe_renamed);
    const lost = out.get(.losses).items.len;
    const left = out.get(.left_out).items.len;
    const exit: u8 = @intFromBool(options.fail_on_loss and lost + unshown > 0);
    const verdict = if (lost > 0)
        try print(a, "checks less: {d} {s}{s}", .{ lost, if (lost == 1) "loss" else "losses", if (left > 0) try print(a, ", and {d} {s} left out", .{ left, targets(left) }) else "" })
    else if (left > 0)
        try print(a, "partial: no loss in what NEW ran, and {d} {s} left out", .{ left, targets(left) })
    else
        "no loss";
    const partial = [2]Cell{ try partialRun(a, new), try partialRun(a, old) };

    var notes: std.ArrayList([]const u8) = .empty;
    if (compared == 0) try notes.append(a, "the recordings have no target in common; they may be of different programs");
    if (std.mem.lessThan(u8, new.started, old.started)) try notes.append(a, "NEW was started before OLD; check which file is which");
    for ([_]struct { []const u8, *const Recording }{ .{ "NEW", &new }, .{ "OLD", &old } }) |side| {
        if (!side[1].records_budgets) try notes.append(a, try print(a, "{s} was made by an earlier release, which does not record the budgets of `Target.with_budget`, the ranges in a proof or the default memory limit; those are not compared", .{side[0]}));
    }

    if (options.json) {
        const Fact = struct { target: []const u8, kind: []const u8, code: Code, old: Cell, new: Cell, why: Cell, text: []const u8 };
        var facts: std.EnumArray(Section, []const Fact) = undefined;
        for (std.enums.values(Section)) |section| {
            const list = try a.alloc(Fact, out.get(section).items.len);
            for (list, out.get(section).items) |*fact, d| fact.* = .{ .target = d.target, .kind = d.kind, .code = d.code, .old = d.old, .new = d.new, .why = d.why, .text = try d.sentence(a) };
            facts.set(section, list);
        }
        return .{ .exit = exit, .text = try std.fmt.allocPrint(a, "{s}\n", .{try std.json.Stringify.valueAlloc(a, .{
            .schema = schema,
            .verdict = if (lost > 0) "checks_less" else if (left > 0) "partial" else "no_loss",
            .exit_code = exit,
            .new = .{ .path = new.path, .status = new.status, .started_at_utc = new.started, .git_rev = new.git_rev, .partial = partial[0] },
            .old = .{ .path = old.path, .status = old.status, .started_at_utc = old.started, .git_rev = old.git_rev, .partial = partial[1] },
            .notes = notes.items,
            .same_machine = losses.sameMachine(),
            .targets_compared = compared,
            .targets_checked_in_neither = neither,
            .losses = facts.get(.losses),
            .left_out = facts.get(.left_out),
            .gains = facts.get(.gains),
            .changed = facts.get(.changed),
            .renamed = facts.get(.renamed),
            .not_compared = facts.get(.not_compared),
        }, .{ .whitespace = .indent_2 })}) };
    }

    var doc = agent.Doc.init(a);
    doc.p("# roc-star report: {s} against {s}\n", .{ new.path, old.path });
    doc.p("verdict: {s} (exit {d})\n", .{ verdict, exit });
    doc.p("compared: {d} {s} in both recordings", .{ compared, targets(compared) });
    if (neither > 0) doc.p(", of which {d} {s} checked in neither", .{ neither, if (neither == 1) "was" else "were" });
    doc.raw("\n");
    if (partial[0]) |why| doc.p("partial: NEW {s}\n", .{why});
    if (partial[1]) |why| doc.p("partial: OLD {s}\n", .{why});
    for (notes.items) |note| doc.p("note: {s}\n", .{note});
    for ([_]struct { Section, []const u8 }{
        .{ .losses, "Checks less" },
        .{ .left_out, "Left out of NEW" },
        .{ .renamed, "Renamed" },
        .{ .gains, "Newly checked" },
        .{ .changed, "Changed" },
        .{ .not_compared, "Not compared" },
    }) |part| {
        const list = out.get(part[0]).items;
        if (list.len == 0) continue;
        doc.section(part[1]);
        for (list) |d| doc.p("- `{s}` ({s}): {s}\n", .{ d.target, d.kind, try d.sentence(a) });
    }
    if (exit != 0) {
        doc.section("To accept this");
        if (lost > 0) doc.raw("- if the change is intended, keep NEW and give it to `--against` from the next run on\n");
        if (unshown > left) doc.raw("- a target that may have been renamed: give it its old name to compare it, or keep NEW and give it to `--against` from the next run on\n");
        if (left > 0) doc.raw("- targets left out: run the whole suite, compare with a recording of the same selection, or name one target with `--target`\n");
    }
    doc.section("Next commands");
    doc.command("read what NEW found", commands.line(a, &.{ exe, "report", new.path }));
    return .{ .exit = exit, .text = doc.buf.items };
}

fn targets(count: usize) []const u8 {
    return if (count == 1) "target" else "targets";
}

/// Why a recording does not cover its whole program, or null.
fn partialRun(a: Allocator, recording: Recording) !Cell {
    var out: std.ArrayList(u8) = .empty;
    if (recording.filtered()) {
        try out.appendSlice(a, "ran only the targets of");
        for ([_][]const u8{ "--only=", "--target=" }) |name| if (recording.option(name)) |option| try out.print(a, " `{s}`", .{option});
    }
    const missing = recording.uncheckedCount();
    if (missing > 0 or is(recording.status, "running") or is(recording.status, "interrupted")) {
        if (out.items.len > 0) try out.appendSlice(a, ", and ");
        const why = if (is(recording.status, "interrupted")) "was interrupted" else if (is(recording.status, "running") and recording.writer_gone != true) "was not finished when it was read" else "ended early";
        try out.print(a, "{s} with {d} {s} not checked", .{ why, missing, targets(missing) });
    }
    return if (out.items.len == 0) null else out.items;
}

/// How fast a growth limit allows a cost to grow, to order two of them.
fn growthPower(text: []const u8) ?f64 {
    if (std.mem.startsWith(u8, text, "Power(") and std.mem.endsWith(u8, text, ")")) return std.fmt.parseFloat(f64, text["Power(".len .. text.len - 1]) catch null;
    for (std.enums.values(growth_limit.Shape)) |shape| if (is(text, shape.roc())) return switch (shape) {
        .constant => 0,
        .logarithmic => 0.001,
        .linear => 1,
        .n_log_n => 1.001,
        .quadratic => 2,
        .cubic => 3,
        .power => null,
        .exponential => std.math.inf(f64),
    };
    return null;
}

/// Whether a claim's verdict answers its question.
fn decides(verdict: []const u8) bool {
    for ([_][]const u8{ "Proved", "Refuted", "Found", "None", "Listed" }) |known| if (is(verdict, known)) return true;
    return false;
}

fn mutantDecided(outcome: []const u8) bool {
    return is(outcome, "Killed") or is(outcome, "KilledByCrash") or is(outcome, "Survived");
}

fn isMutants(kind: []const u8) bool {
    return is(kind, "model_mutants") or is(kind, "fuzz_mutants");
}

fn isAssumption(rule_kind: []const u8) bool {
    return is(rule_kind, "weakly_fair") or is(rule_kind, "strongly_fair");
}

fn one(rows: []const Row) ?Row {
    return if (rows.len > 0) rows[0] else null;
}

fn lookup(rows: []const Row, key: []const u8) ?Row {
    for (rows) |row| if (is(row[0].?, key)) return row;
    return null;
}

fn number(cell: Cell) ?f64 {
    return std.fmt.parseFloat(f64, cell orelse return null) catch null;
}

fn after(text: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, text, prefix)) text[prefix.len..] else null;
}

fn quoted(a: Allocator, text: []const u8) ![]const u8 {
    return print(a, "`{s}`", .{text});
}

fn same(x: Cell, y: Cell) bool {
    return if (x == null or y == null) x == null and y == null else is(x.?, y.?);
}

fn is(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

const print = std.fmt.allocPrint;

const testing = std.testing;

/// A recording in which every kind of target passed, each with something that
/// a later recording can lose.
const base =
    \\UPDATE run_meta SET status='completed',finished_at_utc='x',started_at_utc='2026-01-01T00:00:00Z',command='./app suite',os='linux',arch='x86_64',abi='musl',
    \\ headline_metric='instructions',counter_backend='perf',counter_scope='user',instrumented=1,binary_sha256='old';
    \\INSERT INTO targets(target_id,seq_order,name,kind,status,config_json,budgets_json) VALUES
    \\ (1,1,'parse','fuzz','verified','{"exploration_options":["-max_total_time=60","-runs=1000","-max_len=64"],"performance_options":["--max-allocs=6","--max-allocs-per-byte=2","--per-byte-floor=16","--max-growth=allocs:1.5"]}','["--max-stack-bytes=100"]'),
    \\ (2,2,'lock','model_explore','verified',NULL,NULL),(3,3,'steps','model_explore','passed_bounded',NULL,NULL),
    \\ (4,4,'half','solve','verified',NULL,NULL),(5,5,'mutants','model_mutants','verified',NULL,NULL),(6,6,'sort','bench_workload','verified',NULL,NULL),
    \\ (7,7,'profile parse','profile','verified',NULL,NULL);
    \\INSERT INTO witnesses(witness_id,sha256,byte_len,raw_bytes) VALUES (1,'aa',1,x'01'),(2,'bb',1,x'02');
    \\INSERT INTO fuzz_examples(example_id,target_id,name,revision,witness_id,outcome,duration_ms) VALUES (1,1,'seed','1',1,'passed',1),(2,1,'other','1',2,'passed',1);
    \\INSERT INTO fuzz_goals(goal_id,target_id,name,required,reached) VALUES (1,1,'long',1,1),(2,1,'empty',1,1);
    \\INSERT INTO fuzz_progress_ticks(target_id,tick_idx,elapsed_ms,attempted,accepted,decode_rejected,property_rejected,goals_reached) VALUES (1,0,1,10,8,2,0,1),(1,1,2,1000,900,100,0,2);
    \\INSERT INTO fuzz_regions(region_id,target_id,scope_kind,example_id,name,allocs,reallocs,deallocs,requested_bytes,peak_live_bytes,baseline_status,baseline_allocs,baseline_reallocs,baseline_requested_bytes,baseline_peak_live_bytes)
    \\ VALUES (1,1,'example',1,'work',3,0,3,64,64,'matched',3,0,64,64);
    \\INSERT INTO fuzz_trace_rules(rule_id,target_id,scope_kind,example_id,region_name,rule_kind,arg_a,arg_b,observed_a,observed_b,passed) VALUES (1,1,'example',1,'work','before','open','close',1,1,1);
    \\INSERT INTO model_runs(target_id,mode,verdict,extent,depth_limit,max_depth_reached,total_states,verify_mode,dedup_mode,por_mode) VALUES
    \\ (2,'bfs_search','Holds','Exhausted',100,9,50,'EveryStep','Exact','Off');
    \\INSERT INTO model_runs(target_id,mode,verdict,extent,bounded_reason,depth_limit,max_depth_reached,total_states,verify_mode,dedup_mode,por_mode) VALUES
    \\ (3,'bfs_search','Holds','Bounded','max_steps',5,5,40,'EveryStep','Exact','Off');
    \\INSERT INTO model_rules(rule_id,target_id,name,rule_kind,verdict) VALUES (1,2,'one holder','always','held'),(2,2,'two wait','sometimes','reached'),(3,2,'one holder','step_always','held'),(4,3,'counts','always','bounded');
    \\INSERT INTO solve_claims(claim_id,target_id,name,query_kind,verdict,conflict_budget,certified,input_bits,vacuity_status,expect_mode,ranges_json,diagnostic_json) VALUES
    \\ (1,4,'half is less','prove_when','Proved',1000,1,8,'checked_witnessed','Unsatisfiable','[["0","255"]]',NULL),
    \\ (2,4,'answers','enumerate','Listed',1000,0,8,'not_applicable','Either','[["0","255"]]','{"limit":9,"assignment_count":4,"exhausted":true}');
    \\INSERT INTO mutant_summaries(target_id,mode,baseline_ok) VALUES (5,'model_mutants',1);
    \\INSERT INTO mutant_results(mutant_id,target_id,slot,name,outcome) VALUES (1,5,1,'skip the lock','Killed'),(2,5,2,'leave late','Survived');
    \\INSERT INTO bench_cases(case_id,target_id,case_index,label,runs,warmup_runs,wall_ns,cpu_runs,cpu_wall_ns,start_offset_ms) VALUES (1,6,0,'n=64',1,0,900,1,900,0),(2,6,1,'n=128',1,0,1800,1,1800,0);
    \\INSERT INTO bench_growth_fits(target_id,axis_name,slice_at_json,metric,points,class,max_growth_declared,max_growth_over,max_growth_judged) VALUES (6,'n','null','instructions',5,'linear','Linear',0,1);
;

const later = "UPDATE run_meta SET binary_sha256='new',started_at_utc='2026-01-02T00:00:00Z';";

/// Recordings of one test, each `base` with a change.
const Bed = struct {
    arena: std.heap.ArenaAllocator,
    dir: testing.TmpDir,
    count: usize = 0,

    fn init() Bed {
        return .{ .arena = .init(testing.allocator), .dir = testing.tmpDir(.{}) };
    }

    fn deinit(bed: *Bed) void {
        bed.dir.cleanup();
        bed.arena.deinit();
    }

    fn make(bed: *Bed, change: [:0]const u8) !db.Database {
        const a = bed.arena.allocator();
        const root = try bed.dir.dir.realPathFileAlloc(testing.io, ".", a);
        bed.count += 1;
        const database = try db.Database.create(try std.fmt.allocPrintSentinel(a, "{s}/{d}.sqlite", .{ root, bed.count }, 0));
        errdefer database.close();
        try database.exec("PRAGMA foreign_keys=OFF; BEGIN;");
        try database.exec(base);
        try database.exec(change);
        try database.exec("COMMIT;");
        return database;
    }

    fn run(bed: *Bed, new: db.Database, old: db.Database, options: Options) !Result {
        return compare(bed.arena.allocator(), new, "new.sqlite", old, "old.sqlite", "app", options);
    }

    /// What a comparison says, without the head and the next commands.
    fn body(bed: *Bed, new: db.Database, old: db.Database, options: Options) ![]const u8 {
        const text = (try bed.run(new, old, options)).text;
        const from = std.mem.indexOf(u8, text, "\n## ").?;
        const to = std.mem.indexOf(u8, text, "\n## Next commands").?;
        return std.mem.trim(u8, text[from..@max(from, to)], "\n");
    }
};

const Case = struct {
    /// What makes NEW, and OLD, different from `base`.
    new: [:0]const u8 = "",
    old: [:0]const u8 = "",
    code: Code,
    /// Everything that the comparison says.
    says: []const u8,
};

// Every kind of difference, with a recording pair of its own.
test "a comparison names each thing that is no longer checked, and nothing else" {
    const cases = [_]Case{
        // Gone.
        .{ .code = .target_presence, .new = "DELETE FROM targets WHERE target_id=6;", .says = "## Checks less\n- `sort` (bench_workload): the target is gone" },
        .{ .code = .example_presence, .new = "DELETE FROM fuzz_examples WHERE example_id=2;", .says = "## Checks less\n- `parse` (fuzz): example `other` is gone" },
        .{ .code = .goal_presence, .new = "DELETE FROM fuzz_goals WHERE goal_id=2;", .says = "## Checks less\n- `parse` (fuzz): goal `empty` is gone" },
        .{ .code = .goal_presence, .new = "DELETE FROM model_rules WHERE rule_id=2;", .says = "## Checks less\n- `lock` (model_explore): goal `two wait` (sometimes) is gone" },
        .{ .code = .rule_presence, .new = "DELETE FROM model_rules WHERE rule_id=3;", .says = "## Checks less\n- `lock` (model_explore): rule `one holder` (step_always) is gone" },
        .{ .code = .trace_rule_presence, .new = "DELETE FROM fuzz_trace_rules;", .says = "## Checks less\n- `parse` (fuzz): trace rule `before open close` in region `work` is gone" },
        .{ .code = .claim_presence, .new = "DELETE FROM solve_claims WHERE claim_id=2;", .says = "## Checks less\n- `half` (solve): claim `answers` is gone" },
        .{ .code = .mutant_presence, .new = "DELETE FROM mutant_results WHERE mutant_id=1;", .says = "## Checks less\n- `mutants` (model_mutants): mutant `skip the lock` is gone" },
        .{ .code = .case_presence, .new = "DELETE FROM bench_cases WHERE case_id=2;", .says = "## Checks less\n- `sort` (bench_workload): case `n=128` is gone" },
        .{ .code = .baseline_presence, .new = "UPDATE fuzz_regions SET baseline_status='unbaselined';", .says = "## Checks less\n- `parse` (fuzz): the accepted allocation baseline is gone" },
        // Limits.
        .{ .code = .limit_value, .new = "UPDATE targets SET config_json=replace(config_json,'--max-allocs=6','--max-allocs=50');", .says = "## Checks less\n- `parse` (fuzz): the limit `--max-allocs` is 50, was 6" },
        .{ .code = .limit_value, .new = "UPDATE targets SET budgets_json='[\"--max-stack-bytes=200\"]' WHERE target_id=1;", .says = "## Checks less\n- `parse` (fuzz): the limit `--max-stack-bytes` is 200, was 100" },
        .{ .code = .limit_value, .new = "UPDATE targets SET config_json=replace(config_json,'\"-runs','\"-rss_limit_mb=4096\",\"-runs');", .says = "## Checks less\n- `parse` (fuzz): the limit `--memory-limit` is 4096 MB, was 2048 MB" },
        .{ .code = .limit_value, .new = "UPDATE targets SET config_json=replace(config_json,'floor=16','floor=64');", .says = "## Checks less\n- `parse` (fuzz): the limit `--per-byte-floor` is 64, was 16" },
        .{ .code = .limit_value, .new = "UPDATE targets SET config_json=replace(config_json,',\"--per-byte-floor=16\"','');", .says = "## Checks less\n- `parse` (fuzz): the limit `--per-byte-floor` is 32, was 16" },
        .{ .code = .limit_value, .new = "UPDATE targets SET config_json=replace(config_json,'allocs:1.5','allocs:2');", .says = "## Checks less\n- `parse` (fuzz): the limit `--max-growth=allocs` is 2, was 1.5" },
        .{ .code = .limit_value, .new = "UPDATE bench_growth_fits SET max_growth_declared='Quadratic';", .says = "## Checks less\n- `sort` (bench_workload): the declared `max_growth` is Quadratic, was Linear" },
        .{ .code = .limit_presence, .new = "UPDATE targets SET budgets_json='[]' WHERE target_id=1;", .says = "## Checks less\n- `parse` (fuzz): the limit `--max-stack-bytes` is gone" },
        .{ .code = .limit_presence, .new = "UPDATE bench_growth_fits SET max_growth_declared=NULL;", .says = "## Checks less\n- `sort` (bench_workload): the declared `max_growth` is gone" },
        .{ .code = .limit_presence, .new = "DELETE FROM bench_growth_fits;", .says = "## Not compared\n- `sort` (bench_workload): the declared `max_growth` is unknown, was Linear: NEW has too few sizes to fit a growth" },
        .{ .code = .limit_judged, .new = "UPDATE bench_growth_fits SET max_growth_judged=0,unsettled_reason='too few sizes';", .says = "## Checks less\n- `sort` (bench_workload): the declared `max_growth` is not judged (too few sizes), was judged" },
        .{ .code = .limit_judged, .new = "UPDATE bench_growth_fits SET max_growth_judged=0; UPDATE run_meta SET cpu_model='other';", .says = "## Not compared\n- `sort` (bench_workload): the declared `max_growth` is not judged, was judged: the runs measured on different machines, or with different counters or builds" },
        .{ .code = .limit_judged, .old = "UPDATE run_meta SET headline_metric='ns';", .new = "UPDATE bench_growth_fits SET max_growth_judged=0; UPDATE run_meta SET headline_metric='ns';", .says = "## Not compared\n- `sort` (bench_workload): the declared `max_growth` is not judged, was judged: it is judged on time, which differs from run to run" },
        .{ .code = .baseline_value, .new = "UPDATE fuzz_regions SET baseline_allocs=9;", .says = "## Checks less\n- `parse` (fuzz): the accepted `allocs` of region `work` in example `seed` is 9, was 3" },
        .{ .code = .baseline_presence, .new = "DELETE FROM fuzz_regions; UPDATE run_meta SET os='windows';", .says = "## Not compared\n- `parse` (fuzz): the accepted allocation baseline: each system has a baseline of its own" },
        .{ .code = .goal_required, .new = "UPDATE fuzz_goals SET required=0 WHERE goal_id=1;", .says = "## Checks less\n- `parse` (fuzz): goal `long` is not required, was required" },
        // Fewer inputs, a smaller model, a shallower bound.
        .{ .code = .campaign_inputs, .new = "UPDATE targets SET config_json=replace(config_json,'-runs=1000','-runs=100'); UPDATE fuzz_progress_ticks SET accepted=90,attempted=100 WHERE tick_idx=1;", .says = "## Checks less\n- `parse` (fuzz): the number of inputs that the search accepted is 90 (limited to 60 s and 100 runs), was 900 (limited to 60 s and 1000 runs)" },
        .{ .code = .campaign_inputs, .new = "UPDATE fuzz_progress_ticks SET accepted=90 WHERE tick_idx=1;", .says = "## Not compared\n- `parse` (fuzz): the number of inputs that the search accepted is 90 (limited to 60 s and 1000 runs), was 900 (limited to 60 s and 1000 runs): the limits of the search are not lower, so the number depends on the code and on the speed of the machine" },
        .{ .code = .campaign_presence, .new = "DELETE FROM fuzz_progress_ticks; UPDATE run_meta SET instrumented=0;", .says = "## Checks less\n- `parse` (fuzz): the number of inputs that the search accepted is 0 (built without `--fuzz`, so only the declared examples ran), was 900" },
        .{ .code = .input_size, .new = "UPDATE targets SET config_json=replace(config_json,'-max_len=64','-max_len=8');", .says = "## Checks less\n- `parse` (fuzz): the largest input that the search tries is 8 bytes, was 64 bytes" },
        .{ .code = .input_size, .new = "UPDATE targets SET config_json=replace(config_json,',\"-max_len=64\"','');", .says = "## Not compared\n- `parse` (fuzz): the largest input that the search tries is not set, was 64 bytes: the search chooses the size when `--max-input-size` is not given" },
        .{ .code = .search_depth, .new = "UPDATE model_runs SET depth_limit=3,max_depth_reached=3,total_states=20 WHERE target_id=3;", .says = "## Checks less\n- `steps` (model_explore): the depth of the search is 3, was 5" },
        .{ .code = .search_extent, .new = "UPDATE targets SET status='passed_bounded' WHERE target_id=2; UPDATE model_runs SET extent='Bounded',bounded_reason='max_states' WHERE target_id=2;", .says = "## Checks less\n- `lock` (model_explore): the search is ended at the bound `max_states`, was complete" },
        .{ .code = .search_states, .old = "UPDATE model_runs SET bounded_reason='max_states' WHERE target_id=3;", .new = "UPDATE model_runs SET bounded_reason='max_states',total_states=20 WHERE target_id=3;", .says = "## Checks less\n- `steps` (model_explore): the number of states at which the search stopped is 20, was 40" },
        .{ .code = .search_states, .new = "UPDATE model_runs SET total_states=30 WHERE target_id=2;", .says = "## Changed\n- `lock` (model_explore): the number of states is 30, was 50" },
        .{ .code = .search_method, .new = "UPDATE model_runs SET verify_mode='NewStates' WHERE target_id=2;", .says = "## Checks less\n- `lock` (model_explore): which steps are checked is only steps to a new state, was every step" },
        .{ .code = .search_method, .new = "UPDATE model_runs SET mode='symbolic_bmc' WHERE target_id=2;", .says = "## Not compared\n- `lock` (model_explore): the way it is searched is symbolic_bmc, was bfs_search: the two do not cover the same things" },
        .{ .code = .assumption_presence, .new = "INSERT INTO model_rules(target_id,name,rule_kind,verdict) VALUES (2,'takes turns','weakly_fair','assumption');", .says = "## Checks less\n- `lock` (model_explore): assumption `takes turns` (weakly_fair) is new" },
        .{ .code = .rule_verdict, .new = "UPDATE model_rules SET verdict='unchecked' WHERE rule_id=2;", .says = "## Checks less\n- `lock` (model_explore): `two wait` is unchecked, was reached" },
        // Proofs.
        .{ .code = .claim_certificate, .new = "UPDATE solve_claims SET certified=0;", .says = "## Checks less\n- `half` (solve): claim `half is less` is not certified, was certified" },
        .{ .code = .claim_range, .new = "UPDATE solve_claims SET ranges_json='[[\"0\",\"99\"]]',input_bits=7 WHERE claim_id=1;", .says = "## Checks less\n- `half` (solve): the range of variable 1 of claim `half is less` is 0 to 99, was 0 to 255" },
        .{ .code = .claim_range, .old = "UPDATE solve_claims SET ranges_json='[[\"0\",\"18446744073709551614\"]]' WHERE claim_id=1;", .new = "UPDATE solve_claims SET ranges_json='[[\"1\",\"18446744073709551615\"]]' WHERE claim_id=1;", .says = "## Changed\n- `half` (solve): the range of variable 1 of claim `half is less` is 1 to 18446744073709551615, was 0 to 18446744073709551614" },
        .{ .code = .claim_input_bits, .new = "UPDATE solve_claims SET ranges_json=NULL,input_bits=7 WHERE claim_id=1;", .says = "## Checks less\n- `half` (solve): the size of the input of claim `half is less` is 7 bits, was 8 bits" },
        .{ .code = .claim_premise_check, .new = "UPDATE solve_claims SET vacuity_status='ignored' WHERE claim_id=1;", .says = "## Checks less\n- `half` (solve): whether the premise of claim `half is less` can hold is not checked, was checked" },
        .{ .code = .claim_expected_answer, .new = "UPDATE solve_claims SET expect_mode='Either' WHERE claim_id=1;", .says = "## Checks less\n- `half` (solve): the answer that claim `half is less` expects is any, was Unsatisfiable" },
        .{ .code = .claim_answers, .new = "UPDATE solve_claims SET diagnostic_json='{\"limit\":2,\"assignment_count\":2,\"exhausted\":false}' WHERE claim_id=2;", .says = "## Checks less\n- `half` (solve): the list of answers to claim `answers` is the first 2, was all 4" },
        .{ .code = .claim_question, .new = "UPDATE solve_claims SET query_kind='find',verdict='Found' WHERE claim_id=1;", .says = "## Checks less\n- `half` (solve): the question about claim `half is less` is `find`, was `prove_when`" },
        .{ .code = .claim_question, .new = "UPDATE solve_claims SET query_kind='prove' WHERE claim_id=1;", .says = "## Not compared\n- `half` (solve): the question about claim `half is less` is `prove`, was `prove_when`: one form does not always say less than the other" },
        .{ .code = .claim_verdict, .new = "UPDATE solve_claims SET verdict='GaveUp' WHERE claim_id=1; UPDATE targets SET status='inconclusive' WHERE target_id=4;", .says = "## Checks less\n- `half` (solve): claim `half is less` is GaveUp, was Proved" },
        .{ .code = .mutant_verdict, .new = "UPDATE mutant_results SET outcome='TimedOut' WHERE mutant_id=1; UPDATE targets SET status='inconclusive' WHERE target_id=5;", .says = "## Checks less\n- `mutants` (model_mutants): mutant `skip the lock` is TimedOut, was Killed" },
        // Verdicts.
        .{ .code = .target_verdict, .new = "UPDATE targets SET status='inconclusive',failure_reason='a goal was not reached' WHERE target_id=1;", .says = "## Checks less\n- `parse` (fuzz): the verdict is inconclusive (a goal was not reached), was passed" },
        .{ .code = .target_verdict, .old = "UPDATE targets SET status='finding' WHERE target_id=1;", .new = "UPDATE targets SET status='inconclusive',failure_reason='a goal was not reached' WHERE target_id=1;", .says = "## Checks less\n- `parse` (fuzz): the verdict is inconclusive (a goal was not reached), was failed" },
        .{ .code = .target_not_checked, .new = "UPDATE targets SET status='error',stopped_by='deadline',failure_reason='it took too long' WHERE target_id=2;", .says = "## Checks less\n- `lock` (model_explore): the verdict is not checked (it took too long), was passed" },
        .{ .code = .target_not_checked, .new = "UPDATE targets SET status='pending' WHERE target_id=6; UPDATE run_meta SET status='interrupted';", .says = "## Left out of NEW\n- `sort` (bench_workload): NEW did not check it: the suite ended before it" },
        // A failure decides as much as a pass, and may end before the rest.
        .{ .code = .target_failed, .new = "UPDATE targets SET status='finding' WHERE target_id=2; UPDATE model_runs SET extent='Counterexample',total_states=2 WHERE target_id=2;", .says = "## Not compared\n- `lock` (model_explore): it fails in NEW: how much it checked before that is not compared" },
        .{ .code = .target_failed, .new = "UPDATE targets SET status='finding' WHERE target_id=2; UPDATE model_runs SET verdict='Crashed',extent='Counterexample' WHERE target_id=2; DELETE FROM model_rules WHERE target_id=2;", .says = "## Not compared\n- `lock` (model_explore): it fails in NEW: the model crashed before it recorded its rules" },
        // Another name.
        .{ .code = .target_renamed, .new = "UPDATE targets SET name='mutex' WHERE target_id=2;", .says = "## Renamed\n- `mutex` (model_explore): the name is `mutex`, was `lock`" },
        .{ .code = .target_maybe_renamed, .new = "UPDATE targets SET name='order' WHERE target_id=6;", .says = "## Not compared\n- `sort` (bench_workload): the target is gone: NEW has `order` with the same contents, so this one may have been renamed" },
    };
    var bed = Bed.init();
    defer bed.deinit();
    var covered = std.EnumSet(Code).empty;
    for (cases) |case| {
        errdefer std.debug.print("case: {s}{s}\n", .{ case.old, case.new });
        const a = bed.arena.allocator();
        const old = try bed.make(case.old);
        defer old.close();
        const new = try bed.make(try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ later, case.new }, 0));
        defer new.close();
        try testing.expectEqualStrings(case.says, try bed.body(new, old, .{}));

        // The program output has the same facts, and only a loss or a target
        // that NEW did not check fails, when asked.
        const Fact = struct { code: Code, text: []const u8 };
        const facts = try std.json.parseFromSliceLeaky(struct { losses: []Fact, left_out: []Fact, gains: []Fact, changed: []Fact, renamed: []Fact, not_compared: []Fact }, a, (try bed.run(new, old, .{ .json = true })).text, .{ .ignore_unknown_fields = true });
        const all = try std.mem.concat(a, Fact, &.{ facts.losses, facts.left_out, facts.gains, facts.changed, facts.renamed, facts.not_compared });
        try testing.expectEqual(1, all.len);
        try testing.expectEqual(case.code, all[0].code);
        try testing.expect(std.mem.endsWith(u8, case.says, all[0].text));
        covered.insert(case.code);
        const fails = facts.losses.len + facts.left_out.len > 0 or case.code == .target_maybe_renamed;
        try testing.expectEqual(@intFromBool(fails), (try bed.run(new, old, .{ .fail_on_loss = true })).exit);
        try testing.expectEqual(0, (try bed.run(new, old, .{})).exit);

        // The other way round it is a gain, and never a loss.
        if (facts.losses.len > 0) {
            const back = try bed.run(old, new, .{ .fail_on_loss = true });
            try testing.expect(std.mem.indexOf(u8, back.text, "## Checks less") == null);
            try testing.expect(std.mem.indexOf(u8, back.text, "## Newly checked") != null);
            try testing.expectEqual(0, back.exit);
        }
        for ([_]db.Database{ new, old }) |one_of| {
            const itself = try bed.run(one_of, one_of, .{ .fail_on_loss = true });
            try testing.expectEqualStrings("", try bed.body(one_of, one_of, .{}));
            try testing.expect(std.mem.indexOf(u8, itself.text, "verdict: no loss (exit 0)") != null);
        }
    }
    for (std.enums.values(Code)) |code| {
        errdefer std.debug.print("no case has {t}\n", .{code});
        try testing.expect(covered.contains(code));
    }
}

test "a comparison treats equivalent per-byte floors alike" {
    var bed = Bed.init();
    defer bed.deinit();
    for ([_][2][]const u8{
        .{ ",\"--per-byte-floor=32\"", "" },
        .{ ",\"--per-byte-floor=0\"", ",\"--per-byte-floor=1\"" },
    }) |pair| {
        const change = "UPDATE targets SET config_json=replace(config_json,',\"--per-byte-floor=16\"','{s}');";
        const old = try bed.make(try std.fmt.allocPrintSentinel(bed.arena.allocator(), change, .{pair[0]}, 0));
        defer old.close();
        const new = try bed.make(try std.fmt.allocPrintSentinel(bed.arena.allocator(), later ++ change, .{pair[1]}, 0));
        defer new.close();
        try testing.expectEqualStrings("", try bed.body(new, old, .{ .fail_on_loss = true }));
    }
}

// None of these is something that the project stopped checking.
test "a comparison is silent about chance, speed and another machine" {
    var bed = Bed.init();
    defer bed.deinit();
    const old = try bed.make("");
    defer old.close();
    for ([_][:0]const u8{
        // Slower and faster.
        "UPDATE targets SET duration_ms=99999; UPDATE bench_cases SET wall_ns=wall_ns*9; UPDATE fuzz_progress_ticks SET accepted=700 WHERE tick_idx=1;",
        // Another machine that judged as much. Its system has no baseline here.
        "UPDATE run_meta SET cpu_model='other',counter_backend='kperf';",
        "UPDATE solve_claims SET wall_ns=9,conflicts=8;",
    }) |change| {
        const new = try bed.make(try std.fmt.allocPrintSentinel(bed.arena.allocator(), "{s}{s}", .{ later, change }, 0));
        defer new.close();
        try testing.expectEqualStrings("", try bed.body(new, old, .{ .fail_on_loss = true }));
    }
    // Two runs of one program with the same options: a time limit or a seed
    // made the difference, so it is said but is no loss.
    const again = try bed.make(
        \\UPDATE targets SET status='inconclusive',failure_reason='a goal was not reached' WHERE target_id=1;
        \\UPDATE targets SET status='error',stopped_by='deadline',failure_reason='it took too long' WHERE target_id=2;
        \\UPDATE mutant_results SET outcome='TimedOut' WHERE mutant_id=1;
        \\UPDATE run_meta SET command='./app suite --db=again.sqlite';
    );
    defer again.close();
    const said = try bed.run(again, old, .{});
    try testing.expect(std.mem.indexOf(u8, said.text, "verdict: partial: no loss in what NEW ran, and 1 target left out") != null);
    try testing.expect(std.mem.indexOf(u8, said.text, "- `parse` (fuzz): the verdict is inconclusive (a goal was not reached), was passed: both runs are of the same program with the same options") != null);
    try testing.expect(std.mem.indexOf(u8, said.text, "- `mutants` (model_mutants): mutant `skip the lock` is TimedOut, was Killed: both runs") != null);
    try testing.expect(std.mem.indexOf(u8, said.text, "- `lock` (model_explore): NEW did not check it: it took too long") != null);
}

test "a comparison tells a target that a run left out from one that is gone" {
    var bed = Bed.init();
    defer bed.deinit();
    const old = try bed.make("");
    defer old.close();
    // Only the fuzz target ran, and the program has no benchmark any more.
    const some = later ++ "DELETE FROM targets WHERE target_id>1; UPDATE run_meta SET command='./app suite --target=parse --only=fuzz --db=x';";
    const new = try bed.make(some ++ "UPDATE run_meta SET declared_targets_json='[[\"parse\",\"fuzz\"],[\"lock\",\"model_explore\"],[\"steps\",\"model_explore\"],[\"half\",\"solve\"],[\"mutants\",\"model_mutants\"]]';");
    defer new.close();
    const text = (try bed.run(new, old, .{})).text;
    try testing.expect(std.mem.indexOf(u8, text, "verdict: checks less: 1 loss, and 4 targets left out (exit 0)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "partial: NEW ran only the targets of `--only=fuzz` `--target=parse`\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "- `sort` (bench_workload): the target is gone\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "- `lock` (model_explore): NEW did not run it\n") != null);

    // An earlier release did not record what the program has.
    const unknown = try bed.make(some);
    defer unknown.close();
    const less = try bed.run(unknown, old, .{ .fail_on_loss = true });
    try testing.expect(std.mem.indexOf(u8, less.text, "verdict: partial: no loss in what NEW ran, and 5 targets left out (exit 1)") != null);
    try testing.expect(std.mem.indexOf(u8, less.text, "NEW did not run it, and does not say whether the program still has it") != null);
    // One target of a run that has it is compared as usual.
    const chosen = try bed.run(unknown, old, .{ .fail_on_loss = true, .target = "parse" });
    try testing.expect(std.mem.indexOf(u8, chosen.text, "verdict: no loss (exit 0)\ncompared: 1 target in both recordings\n") != null);
    try testing.expectError(error.NoMatchingTargets, bed.run(unknown, old, .{ .target = "nobody" }));
}

test "a comparison with an earlier release says what that one did not record" {
    var bed = Bed.init();
    defer bed.deinit();
    // The columns that 0.11 did not have.
    const earlier =
        \\ALTER TABLE run_meta DROP COLUMN declared_targets_json; ALTER TABLE targets DROP COLUMN budgets_json; ALTER TABLE solve_claims DROP COLUMN ranges_json;
    ;
    const same_facts = try bed.make(later);
    defer same_facts.close();
    const old = try bed.make(earlier);
    defer old.close();
    // The budget that only NEW records is new as far as anybody knows.
    try testing.expectEqualStrings("", try bed.body(same_facts, old, .{ .fail_on_loss = true }));
    try testing.expect(std.mem.indexOf(u8, (try bed.run(same_facts, old, .{})).text, "\nnote: OLD was made by an earlier release, which does not record the budgets of `Target.with_budget`") != null);
    // It judged by other rules, so a weaker verdict is not a loss.
    const doubt = try bed.make(later ++ "UPDATE bench_growth_fits SET max_growth_judged=0; UPDATE targets SET status='nothing_to_check',failure_reason='it has no input' WHERE target_id=1;");
    defer doubt.close();
    const text = (try bed.run(doubt, old, .{})).text;
    try testing.expect(std.mem.indexOf(u8, text, "verdict: no loss (exit 0)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "the declared `max_growth` is not judged, was judged: one recording was made by an earlier release") != null);
    try testing.expect(std.mem.indexOf(u8, text, "- `parse` (fuzz): the verdict is not checked (it has no input), was passed: one recording was made by an earlier release") != null);
    // The other way round, a limit may still be there.
    try testing.expectEqualStrings("## Not compared\n- `parse` (fuzz): the limit `--max-stack-bytes` is gone: NEW does not record the budgets that the program declares, and one of them may set it", try bed.body(old, same_facts, .{}));
}

test "two growth limits are ordered by what they allow" {
    try testing.expectEqual(1.5, growthPower("Power(1.5)").?);
    var before: f64 = -1;
    for ([_][]const u8{ "Constant", "Logarithmic", "Linear", "NLogN", "Quadratic", "Cubic", "Exponential" }) |text| {
        try testing.expect(growthPower(text).? > before);
        before = growthPower(text).?;
    }
    try testing.expectEqual(null, growthPower("Sideways"));
}
