import Fuzz
import Health
import Solve
import SolveDsl
import Star
import SymbolicModel
import SymbolicShape
import Target
import Recording
import Telemetry

## Describe a system as a state machine, say what must be true of it, and check
## that several ways. The engines are pure functions of ordinary Roc values, so
## they run in a plain `expect` under `roc test`, and inside a fuzz target
## unchanged.
##
## A [`Machine`](#Model.Machine) is where the system starts, which events are
## enabled in each state, and what each event does. A state is the whole
## snapshot of the system, not one named node of a chart. Its `rules` say what
## must always be true and, as goals, what some run must reach. Start with a
## search in an `expect`:
##
## ```roc
## counter : Model.Machine(U64, [Up, Down])
## counter = {
## 	init: 0,
## 	enabled: |n| if (n == 0) [Up] else if (n == 3) [Down] else [Up, Down],
## 	step: |n, event| match event {
## 		Up => n + 1
## 		Down => n - 1
## 	},
## 	rules: [Model.always("never above three", |n| n <= 3), Model.sometimes("reaches three", |n| n == 3)],
## }
##
## expect Model.check(counter, { depth: 10 }) == { verdict: Holds(Exhausted), states: 4, depth: 3 }
## ```
##
## The engines, weakest assumption first:
##
## - [`check`](#Model.check) visits every state within a number of steps of `init`,
##   and [`explore`](#Model.explore) is the same search with a full report.
## - [`walk`](#Model.walk) follows one path chosen by a list of bytes: the body of a fuzz target.
## - [`replay`](#Model.replay) follows one path given as a list of events: a regression test.
##   [`apply`](#Model.apply) does the same without asking whether each event is enabled.
## - [`step_from`](#Model.step_from) starts at any state at all and takes each event once.
##
## ## Under a fuzzer
##
## [`walk_target`](#Model.walk_target), [`apply_target`](#Model.apply_target) and
## [`step_target`](#Model.step_target) make a fuzz target from a machine. Each
## checks every rule and reports a broken one as a crash, so the runner
## saves, replays and minimises it like any other finding.
##
## ```roc
## app [target] { star: platform "PLATFORM_URL" }
##
## import star.Model
## import Index
##
## target = Model.apply_target({ name: "index", machine: Index.machine, decode: Index.path, examples: [] })
## ```
##
## Each target declares the machine's goals to the runner and marks the ones
## an input reaches. The campaign report then lists every goal with the first
## input that reached it, and the goals no input reached, and a campaign that
## leaves one unreached is `inconclusive`: it passed every rule without going
## where the model says a run must go. Replay a goal's witness with
## `TARGET replay`, or keep it with `TARGET retain` and add the `Fuzz.saved`
## declaration it prints to the target's `examples`, after which
## `TARGET check` reaches that goal every time.
##
## ## A recorded run
##
## Code that cannot run inside a target, such as a native host or an app
## that talks to a network, can record what it did.
## [`check_trace`](#Model.check_trace) checks the recorded events against a
## machine. [`check_recording`](#Model.check_recording) checks a recording
## file: it reads what the file says of its own integrity before any row,
## and accepts only a recording that lost no record and whose run ended.
## [`trace_target`](#Model.trace_target) makes the same check a target, so
## `TARGET validate` and `TARGET replay FILE` give a recording's verdict.
##
## ## Rules about steps
##
## A rule is about a state or about one step. A rule about a step is handed
## the state before, the event and the state after, and goes in the same
## list:
##
## ```roc
## Model.step_always("one at a time", |{ before, event: _, after }| after == before + 1 or before == after + 1)
## Model.step_sometimes("comes down from three", |{ before, event, after: _ }| event == Down and before == 3)
## ```
##
## Every engine checks every rule of the machine it is given, so a goal is
## written once and a search, a walk, a replayed path and a single step all
## grade it. See [`Transition`](#Model.Transition).
##
## ## What a search remembers
##
## By default an exact key must distinguish states. A revisit is compared
## with the stored state using `==`. Equality must include everything read by
## the machine and its rules. `EveryStep` checks the result of each concrete
## step, but cannot restore paths lost through deliberate symmetry reduction.
## See [`Options`](#Model.Options) for the checks on reduced searches.
##
## ## When the code under test crashes
##
## Roc code cannot catch a crash, so a `crash` or an integer overflow inside
## `enabled`, `step` or a rule ends the engine with no verdict and no trace.
## `roc test` runs each top-level `expect` on its own and reports the crashed
## one as failed with the crash message, and that is all it knows. A fuzz
## campaign does better: the runner saves the input that crashed, and the
## `show` of an [`apply_target`](#Model.apply_target) prints that input's path
## without running it.
Model := [].{

	## Something that must be true of a machine, listed in its `rules`. The
	## `Str` names the rule in every verdict, so write it as the sentence you
	## want to read when it fails.
	##
	## A rule is about a state ([`always`](#Model.always), [`sometimes`](#Model.sometimes),
	## [`at_rest`](#Model.at_rest), [`always_reachable`](#Model.always_reachable)),
	## about eventual progress and fairness ([`eventually`](#Model.eventually),
	## [`leads_to`](#Model.leads_to), [`weakly_fair`](#Model.weakly_fair),
	## [`strongly_fair`](#Model.strongly_fair)), or about one step
	## ([`step_always`](#Model.step_always), [`step_sometimes`](#Model.step_sometimes)). Every
	## engine checks state and step rules, while only a search checks
	## `always_reachable`, liveness, and fairness rules.
	## [`check_trace`](#Model.check_trace) leaves `at_rest` alone as well: a
	## recording says where a run stopped, not what else was enabled there.
	##
	## `truth` is what a rule's check returns. Every engine here takes rules
	## whose checks return `Bool`.
	Rule(state, event, truth) := [
		Always(Str, state -> truth),
		Sometimes(Str, state -> truth),
		AtRest(Str, state -> truth),
		AlwaysReachable(Str, state -> truth),
		Eventually(Str, state -> truth),
		LeadsTo(Str, state -> truth, state -> truth),
		WeaklyFair(Str, event -> truth),
		StronglyFair(Str, event -> truth),
		StepAlways(Str, Transition(state, event) -> truth),
		StepSometimes(Str, Transition(state, event) -> truth),
	]

	## A rule that must hold in every state an engine visits, the first included:
	## what other tools call an invariant.
	##
	## ```roc
	## Model.always("never above three", |n| n <= 3)
	## ```
	always : Str, (state -> truth) -> Rule(state, event, truth)
	always = |name, holds| Always(name, holds)

	## A goal: a rule that some visited state must satisfy. It guards against
	## a model that passes only because it never gets anywhere interesting,
	## as a cover point does in hardware verification.
	## Only a search can say a goal was never reached; a path reports the
	## ones it did reach, and a fuzz campaign reports the ones no input
	## reached.
	##
	## ```roc
	## Model.sometimes("reaches three", |n| n == 3)
	## ```
	sometimes : Str, (state -> truth) -> Rule(state, event, truth)
	sometimes = |name, goal| Sometimes(name, goal)

	## A rule for states where the machine has come to rest: no event is
	## enabled, or every enabled event leaves the state exactly as it was.
	## Such a state must satisfy `allowed`, otherwise the machine is stuck there
	## and the engines report a `Deadlock`. With no `at_rest` rule, resting
	## anywhere is fine.
	##
	## ```roc
	## Model.at_rest("a lift rests only at the ground floor", |floor| floor == 0)
	## ```
	at_rest : Str, (state -> truth) -> Rule(state, event, truth)
	at_rest = |name, allowed| AtRest(name, allowed)

	## A rule that from every visited state, some state satisfying `target` can
	## still be reached. A state from which none can is stranded, and a search
	## reports `Stranded` with a shortest trace to it.
	##
	## A [`sometimes`](#Model.sometimes) goal is met once one run gets there. An
	## [`at_rest`](#Model.at_rest) rule only sees a machine that has stopped. This
	## rule also sees one that is stuck while something else keeps moving, such
	## as a caller that can never finish beside a link that goes up and down.
	## Supervisory control calls a machine that meets this rule nonblocking.
	##
	## A state the depth limit kept the search from stepping from counts as one
	## that can still get there, so `Stranded` is final even when the search is
	## `Bounded`. Only a search checks this rule; the engines that follow one
	## path leave it alone.
	##
	## ```roc
	## Model.always_reachable("the lift can always get back down", |floor| floor == 0)
	## ```
	always_reachable : Str, (state -> truth) -> Rule(state, event, truth)
	always_reachable = |name, target| AlwaysReachable(name, target)

	## A liveness rule: along every maximal fair run from `init`, some state
	## must satisfy `target`. A fair run that loops forever or halts without
	## meeting `target` is reported as `Unfulfilled` with a lasso (`stem` and
	## repeating `cycle`, or an empty `cycle` if the machine halted).
	##
	## Only a search checks this rule; single-path engines leave it alone.
	eventually : Str, (state -> truth) -> Rule(state, event, truth)
	eventually = |name, target| Eventually(name, target)

	## A response liveness rule (`trigger ~> response`): whenever a reachable
	## state satisfies `trigger`, every maximal fair continuation from that
	## state must reach a state satisfying `response`.
	##
	## Only a search checks this rule; single-path engines leave it alone.
	leads_to : Str, (state -> truth), (state -> truth) -> Rule(state, event, truth)
	leads_to = |name, trigger, response| LeadsTo(name, trigger, response)

	## A weak fairness assumption for liveness rules: if an event matching
	## `matches` stays continuously enabled along a cycle, it must eventually
	## be taken. Unfair cycles that starve it are ruled out as counterexamples.
	weakly_fair : Str, (event -> truth) -> Rule(state, event, truth)
	weakly_fair = |name, matches| WeaklyFair(name, matches)

	## A strong fairness assumption for liveness rules: if an event matching
	## `matches` is enabled infinitely often along a cycle, it must eventually
	## be taken. Unfair cycles that starve it are ruled out as counterexamples.
	strongly_fair : Str, (event -> truth) -> Rule(state, event, truth)
	strongly_fair = |name, matches| StronglyFair(name, matches)

	## A rule that must hold of every step an engine takes. It is handed a
	## [`Transition`](#Model.Transition).
	##
	## ```roc
	## Model.step_always("one at a time", |{ before, event: _, after }| after == before + 1 or before == after + 1)
	## ```
	step_always : Str, (Transition(state, event) -> truth) -> Rule(state, event, truth)
	step_always = |name, holds| StepAlways(name, holds)

	## A goal about a step: some step taken must satisfy it.
	##
	## ```roc
	## Model.step_sometimes("comes down from three", |{ before, event, after: _ }| event == Down and before == 3)
	## ```
	step_sometimes : Str, (Transition(state, event) -> truth) -> Rule(state, event, truth)
	step_sometimes = |name, goal| StepSometimes(name, goal)

	## A transition: the state before, the event, and the state after. To step
	## the machine is to take one transition.
	##
	## A step rule reads all three, so a fact about what just happened ("a live
	## key was removed", "the count never drops by more than one") needs no
	## field in the state to remember it. That matters to a search: memory kept
	## in the state multiplies the states.
	##
	## A search checks a step rule on every step it takes, including a step
	## that leads back to a state already met. [`walk`](#Model.walk), [`replay`](#Model.replay)
	## and [`apply`](#Model.apply) check it on every step of their path, and
	## [`step_from`](#Model.step_from) on each step it takes from its state.
	Transition(state, event) : { before : state, event : event, after : state }

	## The machine: where it starts, which events are enabled in a state, what
	## each event does, and what must be true. `enabled` must list only the
	## events whose guard holds in that state, because every engine but
	## [`apply`](#Model.apply) picks from that list and nowhere else, and calls
	## `step` only with an event it returned for that state.
	Machine(state, event) : {
		init : state,
		enabled : state -> List(event),
		step : state, event -> state,
		rules : List(Rule(state, event, Bool)),
	}

	## The names of a machine's goals, its `sometimes` and `step_sometimes`
	## rules, in the order they are written: the inventory a fuzz target
	## declares to the runner. Repeated rule names are disambiguated by
	## one-based rule position, with trailing `#` as needed.
	##
	## ```roc
	## expect Model.goals(counter) == ["reaches three"]
	## ```
	goals : Machine(state, event) -> List(Str)
	goals = |machine| {
		rules = sorted(machine.rules)
		waiting(rules.goals, rules.step_goals)
	}

	## How much a search covered.
	##
	## - `Exhausted`: the search finished, including any required unreduced
	##   independence validation.
	## - `Bounded`: a depth or state limit stopped the search. State rules
	##   and `at_rest` include the frontier. Step rules and graph edges
	##   cover expanded states only.
	## - `Conditional`: a reduction relies on an assumption. Check
	##   `bounded_reason` for additional limits.
	Extent : [Exhausted, Bounded, Conditional]

	## Why a candidate sleep-set independence predicate failed validation.
	##
	## - `Reflexive`: `independent(a, a)` returned `Bool.True` for an enabled event `a`.
	## - `Asymmetric`: `independent(a, b)` and `independent(b, a)` disagreed.
	## - `DisablesPeer`: `independent(a, b)` returned `Bool.True`, but taking `first`
	##   disabled `second`.
	## - `NonCommuting`: `independent(a, b)` returned `Bool.True` and both stayed
	##   enabled, but `key(step(step(s, first), second)) != key(step(step(s, second), first))`.
	IndependenceFailureKind : [Reflexive, Asymmetric, DisablesPeer, NonCommuting, KeyCollision]

	## Witness to an unsound sleep-set independence predicate at the state
	## reached by `trace` for the enabled event pair `(first, second)`.
	IndependenceViolation(event) : {
		kind : IndependenceFailureKind,
		trace : List(event),
		first : event,
		second : event,
	}

	## Options for [`check_independence`](#Model.check_independence).
	IndependenceOptions(state, event, key) := {
		depth : U64,
		key : state -> key,
		independent : event, event -> Bool,
		max_states : U64 ?? U64.highest,
	}

	## Verdict of [`check_independence`](#Model.check_independence).
	IndependenceVerdict(event) : [
		Valid({ states : U64, pairs_checked : U64, extent : Extent }),
		Unsound(IndependenceViolation(event)),
	]

	## What a search concluded.
	##
	## - `Holds`: no rule failed, as far as the extent says.
	## - `Vacuous`: no rule failed and every goal was met, but the search,
	##   which left no state unvisited, had nothing to test. `reason` says
	##   what never happened; see [`Idle`](#Model.Idle).
	## - `Violated`: an `always` rule failed. `trace` is a shortest list of
	##   events from `init` to a state, or through a step, that breaks any
	##   `always` rule. The search stopped there.
	## - `Deadlock`: `trace` leads to a resting state its `at_rest` rule
	##   forbids. The search stopped there.
	## - `Stranded`: no `always` rule failed, and `trace` is a shortest list of
	##   events to a state from which this `always_reachable` rule's target can
	##   never be reached. Every state reachable from there was visited, so
	##   this holds whatever the extent.
	## - `Unfulfilled`: no safety, deadlock, or reachability rule failed, and a
	##   fair run along `stem` halts (`cycle == []`) or repeats `cycle` forever
	##   without fulfilling this `eventually` or `leads_to` rule.
	## - `Unreached`: no `always` rule failed, and no state visited or step
	##   taken satisfied this `sometimes` rule. When the extent is `Exhausted`
	##   none ever will.
	## - `KeyCollision`: unequal states share a key. Use full-state keys.
	## - `PorUnsound`: sleep-set partial-order validation detected that
	##   `options.independent` violates irreflexivity, symmetry, enabledness
	##   preservation, or key-commutativity at `trace`. The search stopped there.
	Verdict(event) : [
		Holds(Extent),
		Vacuous({ reason : Idle }),
		Violated({ rule : Str, trace : List(event) }),
		Deadlock({ rule : Str, trace : List(event) }),
		Stranded({ rule : Str, trace : List(event) }),
		Unfulfilled({ rule : Str, stem : List(event), cycle : List(event) }),
		Unreached({ rule : Str, extent : Extent }),
		KeyCollision({ trace : List(event) }),
		PorUnsound(IndependenceViolation(event)),
	]

	## What never happened in a search that visited every reachable state.
	##
	## - `NoStep`: no event is enabled in `init`, so no step was ever taken.
	## - `NeverTriggered`: no state meets the trigger of these `leads_to`
	##   rules, so nothing had to follow.
	Idle : [NoStep, NeverTriggered(List(Str))]

	## A verdict with the size of the search behind it: the number of distinct
	## states visited, and how many events the farthest of them is from `init`
	## (for `Violated`, the length of the trace).
	Search(event) : { verdict : Verdict(event), states : U64, depth : U64 }

	## Visit every state reachable from `init` in at most `depth` events,
	## nearest first, remembering the states already seen.
	##
	## The states are held in memory and compared by value, so this is for
	## small configurations: shrink the sizes until the search is `Exhausted`.
	##
	## A state equal to one already seen is dropped before any rule sees it, so
	## the state's `==` must not call two different states equal. See "What a
	## search remembers" above, and [`explore`](#Model.explore) for the way out.
	##
	## A broken safety rule comes back with a shortest trace that breaks it:
	##
	## ```roc
	## expect {
	## 	strict = { ..counter, rules: [Model.always("never reaches two", |n| n < 2)] }
	## 	Model.check(strict, { depth: 10 }) == { verdict: Violated({ rule: "never reaches two", trace: [Up, Up] }), states: 3, depth: 2 }
	## }
	## ```
	check : Machine(state, event), { depth : U64 } -> Search(event)
		where [state.is_eq : state, state -> Bool, state.to_hash : state, Hasher -> Hasher, event.is_eq : event, event -> Bool]
	check = |machine, { depth }| {
		report = explore_with(machine, { depth, key: itself, verify: NewStates }, ExactKey)
		{ verdict: report.verdict, states: report.states, depth: report.depth }
	}

	## How to search. Only `depth` and `key` must be given.
	##
	## - `depth`: stop after this many events from `init`.
	## - `key`: a hashable identity for states. The state itself needs
	##   equality even when it has no hash.
	## - `key_mode`: `CheckIdentity` compares states on revisiting exact
	##   keys. `AssumeSymmetry` permits merging states for safety checks,
	##   returning `Conditional`. Temporal, recovery, resting-state and
	##   active partial-order checks always compare states on revisits.
	## - `verify`: defaults to `EveryStep`, checking state rules on the state
	##   after every step before asking whether its key was met, so a broken
	##   state cannot hide behind an equal key. `NewStates` checks state rules
	##   once per new key (faster when `key` is injective, as in [`check`](#Model.check)
	##   and [`explore_exact_target`](#Model.explore_exact_target)). Rules about
	##   steps are checked on every step either way.
	## - `blame`: with `FirstRule`, `blamed` names the one rule the verdict
	##   names. With `EveryRule` it names every `always` rule the offending
	##   state and step break, so the order of the rules does not decide which
	##   is blamed. Every rule is then called on a state that already broke
	##   one, so they must not crash on such a state.
	## - `max_states`: stop after reaching at least this many distinct states,
	##   checked between complete node expansions so `Bounded` never leaves
	##   partially-expanded states.
	## - `independent`: `Independent(fn)` checks all expanded pairs and leaves
	##   the result conditional. `ValidateIndependent(fn)` additionally checks
	##   the unreduced search first using the same bounds. Both require an
	##   injective `key`, symmetry, irreflexivity, and global commutativity with
	##   enabledness preservation on all reachable states; validate with
	##   [`check_independence`](#Model.check_independence). Automatically disabled
	##   when step rules, temporal/liveness rules, or `Fingerprint128` are used.
	## - `dedup`: `Exact` stores full keys in `seen`, while `Fingerprint128(fp)`
	##   stores 128-bit `(U64, U64)` fingerprints paired automatically with
	##   `verify: EveryStep`. Fingerprint-only safety searches are conditional.
	Options(state, event, key) := {
		depth : U64,
		key : state -> key,
		verify : [NewStates, EveryStep] ?? EveryStep,
		blame : [FirstRule, EveryRule] ?? FirstRule,
		max_states : U64 ?? U64.highest,
		independent : [None, Independent((event, event -> Bool)), ValidateIndependent((event, event -> Bool))] ?? None,
		dedup : [Exact, Fingerprint128(key -> (U64, U64))] ?? Exact,
		key_mode : [CheckIdentity, AssumeSymmetry] ?? CheckIdentity,
	}

	## Everything a search found.
	##
	## - `verdict`: as [`check`](#Model.check) gives it, naming the first problem.
	## - `states`: the distinct keys visited. `depth`: how many events the
	##   farthest of them is from `init` (for `Violated`, the length of the
	##   trace). `steps`: how many steps were taken and checked.
	## - `blamed`: the `always` or `at_rest` rules the offending state and step
	##   break, state rules first, or for `Stranded`/`Unfulfilled` the rules
	##   violated; see `blame` in [`Options`](#Model.Options). Empty unless the
	##   verdict is `Violated`, `Deadlock`, `Stranded` or `Unfulfilled`.
	## - `reached`: every goal that was met, in the order the rules are
	##   written, each with a shortest trace that meets it.
	## - `unreached`: every goal that was not met, not only the first. After
	##   `Violated` or `Deadlock` the search stopped early, so these two lists
	##   say only how far it had got.
	## - `bounded_reason`: `None` when `Exhausted` or stopped by a safety
	##   finding, `Depth` when stopped by `depth`, or `States` when stopped by
	##   `max_states`.
	## - `resting`: a shortest trace to a state from which no event leads to
	##   another state, if the search stepped from one. Only an `at_rest` rule
	##   says whether the machine may stop there.
	## - `untriggered`: every `leads_to` rule whose trigger held in no state
	##   visited. When the extent is `Exhausted` none ever will.
	Report(event) : {
		verdict : Verdict(event),
		states : U64,
		depth : U64,
		steps : U64,
		blamed : List(Str),
		reached : List({ rule : Str, trace : List(event) }),
		unreached : List(Str),
		bounded_reason : [None, Depth, States],
		resting : [NoneSeen, After(List(event))],
		untriggered : List(Str),
	}

	## The search behind [`check`](#Model.check), with the whole of what it found and a
	## say in how it runs: see [`Options`](#Model.Options) and [`Report`](#Model.Report).
	##
	## ```roc
	## report = Model.explore(machine, { depth: 100, key: |state| state.reference, verify: EveryStep })
	## ```
	##
	## Both the state and its key need equality. Only the key needs a hash.
	explore : Machine(state, event), Options(state, event, key) -> Report(event)
		where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
	explore = |machine, options| explore_with(machine, options, CustomKey)

	## Validate a candidate sleep-set independence predicate with a bounded
	## non-POR breadth-first search. At every expanded state `s` and enabled
	## pair `(a, b)`, verifies irreflexivity (`!indep(a, a)`), symmetry
	## (`indep(a, b) == indep(b, a)`), enabledness preservation, and
	## key-commutativity (`key(step(step(s, a), b)) == key(step(step(s, b), a))`).
	check_independence : Machine(state, event), IndependenceOptions(state, event, key) -> IndependenceVerdict(event)
		where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
	check_independence = |machine, options| {
		var $seen = Dict.empty().insert((options.key)(machine.init), machine.init)
		var $frontier = [{ state: machine.init, trace: [] }]
		var $level = 0.U64
		var $pairs_checked = 0.U64
		var $budget_stopped = Bool.False
		while $level < options.depth and !$frontier.is_empty() and !$budget_stopped and $seen.len() < options.max_states {
			var $next = []
			for node in $frontier {
				if $seen.len() >= options.max_states {
					$budget_stopped = Bool.True
					break
				}
				enabled = (machine.enabled)(node.state)
				var $peers = []
				for event in enabled {
					after = (machine.step)(node.state, event)
					match check_transition_independence({
						machine,
						key: options.key,
						independent: options.independent,
						trace: node.trace,
						peers: $peers,
						event,
						after,
					}) {
						SpotUnsound(violation) => return Unsound(violation)
						SpotOk(checked) => {
							$pairs_checked = $pairs_checked + checked
							$peers = $peers.append({ event, after })
						}
					}
					after_key = (options.key)(after)
					match $seen.get(after_key) {
						Ok(original) => if original != after {
							return Unsound({ kind: KeyCollision, trace: node.trace, first: event, second: event })
						}
						Err(_) => {
							$seen = $seen.insert(after_key, after)
							$next = $next.append({ state: after, trace: node.trace.append(event) })
						}
					}
				}
			}
			$frontier = $next
			$level = $level + 1
		}
		extent = if ($budget_stopped or !$frontier.is_empty()) Bounded else Exhausted
		Valid({ states: $seen.len(), pairs_checked: $pairs_checked, extent })
	}

	## Configure a deterministic breadth-first search for `Star.suite`.
	## `state_fields` supplies named values for the comparison between two
	## states in a report. `events` can list event kinds that may stay disabled
	## for the entire search. Set `paired_target_name` to link the report to
	## a companion fuzz target in the same suite.
	ExploreTarget(state, event, key) := {
		name : Str,
		machine : Machine(state, event),
		options : Options(state, event, key),
		show_state : state -> Str,
		show_event : event -> Str,
		state_fields : state -> List({ key : Str, value : Str }) ?? no_fields,
		events : List(event) ?? [],
		paired_target_name : Str ?? "",
	}

	## Search a model as a suite member, with coverage and the shortest witness
	## for each reached goal. A depth-limited pass is reported as bounded.
	explore_target : ExploreTarget(state, event, key) -> Target
		where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
	explore_target = |config| Target.new_verification({
		name: config.name,
		kind: ModelExplore,
		run!: || explore_report_with!(config, CustomKey),
	}).with_paired_target(config.paired_target_name)

	## Configure a deterministic full-state breadth-first search for `Star.suite`.
	## Fixes `key: |state| state`, `dedup: Exact`, and `verify: NewStates` so
	## full-state models run at full speed without a custom-key caveat.
	ExploreExactTarget(state, event) := {
		name : Str,
		machine : Machine(state, event),
		depth : U64,
		blame : [FirstRule, EveryRule] ?? FirstRule,
		max_states : U64 ?? U64.highest,
		independent : [None, Independent((event, event -> Bool)), ValidateIndependent((event, event -> Bool))] ?? None,
		show_state : state -> Str,
		show_event : event -> Str,
		state_fields : state -> List({ key : Str, value : Str }) ?? no_fields,
		events : List(event) ?? [],
		paired_target_name : Str ?? "",
	}

	## Search a model by its full state as a suite member, fixing `key` to the
	## whole state and `verify: NewStates` with no custom-key caveat.
	explore_exact_target : ExploreExactTarget(state, event) -> Target
		where [state.is_eq : state, state -> Bool, state.to_hash : state, Hasher -> Hasher, event.is_eq : event, event -> Bool]
	explore_exact_target = |config| Target.new_verification({
		name: config.name,
		kind: ModelExplore,
		run!: || explore_report_with!(
			{
				name: config.name,
				machine: config.machine,
				options: {
					depth: config.depth,
					key: itself,
					verify: NewStates,
					blame: config.blame,
					max_states: config.max_states,
					independent: config.independent,
					dedup: Exact,
				},
				show_state: config.show_state,
				show_event: config.show_event,
				state_fields: config.state_fields,
				events: config.events,
				paired_target_name: config.paired_target_name,
			},
			ExactKey,
		),
	}).with_paired_target(config.paired_target_name)

	## Canonical multiset counts for symmetric finite-state actors (ordered by
	## `tag_index : a -> U64`, given `tag_count : U64`), returning a hashable
	## `List(U64)` of length `tag_count`.
	canonical_bag : List(a), U64, (a -> U64) -> List(U64)
	canonical_bag = |items, tag_count, tag_index| {
		var $counts = List.repeat(0, tag_count)
		for item in items {
			idx = tag_index(item)
			if idx >= tag_count {
				crash "Model.canonical_bag: tag_index (${idx.to_str()}) must be less than tag_count (${tag_count.to_str()})"
			}
			prev = $counts.get(idx) ?? 0
			$counts = $counts.set(idx, prev + 1) ?? $counts
		}
		$counts
	}

	## Canonical first-occurrence ID renumbering for lists of opaque actor or
	## key IDs (`0, 1, 2, ...`).
	renumber_ids : List(id) -> List(U64)
		where [id.is_eq : id, id -> Bool]
	renumber_ids = |ids| {
		var $seen = []
		var $out = []
		for id in ids {
			match position($seen, id) {
				Ok(idx) => {
					$out = $out.append(idx)
				}
				Err(NotFound) => {
					idx = $seen.len()
					$seen = $seen.append(id)
					$out = $out.append(idx)
				}
			}
		}
		$out
	}

	## Compute a deterministic 128-bit BLAKE3 fingerprint `(lo, hi)` of any
	## encodable key via `Fuzz.encode`. Keys containing `Dict` or `Set` must
	## canonicalize entry order before fingerprinting.
	blake3_fingerprint : key -> (U64, U64)
		where [key.Fuzz.Encodable]
	blake3_fingerprint = |value| {
		digest = Crypto.BLAKE3.hash(Fuzz.encode(value)).to_bytes()
		(read_le_u64(digest, 0), read_le_u64(digest, 8))
	}

	## The shortest trace the search found that meets the goal with this name.
	## Keep it as a regression with [`replay`](#Model.replay), or as a fuzz
	## target's example with [`walk_example`](#Model.walk_example).
	##
	## ```roc
	## expect Model.witness(Model.explore(counter, { depth: 10, key: |n| n }), "reaches three") == Ok([Up, Up, Up])
	## ```
	witness : Report(event), Str -> Try(List(event), [NotReached])
	witness = |report, rule| match report.reached.find_first(|met| met.rule == rule) {
		Ok(met) => Ok(met.trace)
		Err(_) => Err(NotReached)
	}

	## A report in plain words: the verdict, then what the search covered, and
	## so what the verdict does and does not establish.
	##
	## ```roc
	## expect Model.explain(Model.explore(counter, { depth: 10, key: |n| n })) == "Holds for every reachable state. The search ran out of new states: 4 visited, the farthest 3 events from the start, with 6 steps checked. Goals reached: 1 of 1."
	## ```
	explain : Report(event) -> Str
	explain = |report| {
		said = explain_verdict(report)
		unseen = match report.verdict {
			Holds(_) | Unreached(_) if !report.untriggered.is_empty() => " The trigger of ${quoted(report.untriggered)} never held, so nothing had to follow."
			_ => ""
		}
		idle = match report.verdict {
			Holds(_) if report.steps == 0 => " No step was taken, so nothing was tested."
			_ => ""
		}
		"${said}${idle}${unseen}"
	}

	## What happened along one path.
	##
	## `trace` holds the events actually taken, `state` is where the path
	## ended, and `reached` names the goals met on the way, by a state or by
	## a step.
	##
	## - `Completed`: every choice was taken, or nothing more could happen, and no rule failed.
	## - `Violated`: an `always` rule failed in `state`, or a `step_always`
	##   rule on the step into it. The path stops there.
	## - `Deadlock`: the path ended at rest in a state its `at_rest` rule forbids.
	## - `Disabled`: only from [`replay`](#Model.replay). The event at index `at`
	##   was not enabled in `state`.
	Run(state, event) : {
		trace : List(event),
		state : state,
		reached : List(Str),
		verdict : [Completed, Violated({ rule : Str }), Deadlock({ rule : Str }), Disabled({ at : U64 })],
	}

	## Follow one path from `init`, letting each byte choose among the events
	## enabled at that moment (`byte % count`). Every byte list is therefore a
	## valid path and none is ever rejected. The path ends when the bytes run
	## out, an `always` rule fails, or nothing can happen.
	##
	## This is the body of a fuzz target: pass it the fuzzer's bytes and crash
	## unless the verdict is `Completed`. The same bytes always give the same
	## path, and a shorter byte list gives a prefix of it, so the fuzzer's
	## minimiser shortens the trace. Only the first 256 enabled events in a
	## state can be chosen: use [`apply`](#Model.apply) for a wider choice.
	##
	## ```roc
	## # At 0 only `Up` is enabled; at 1 and 2, byte 0 picks `Up` and byte 1 `Down`.
	## expect Model.walk(counter, [0, 0, 1]) == { trace: [Up, Up, Down], state: 1, reached: [], verdict: Completed }
	## ```
	walk : Machine(state, event), List(U8) -> Run(state, event)
		where [state.is_eq : state, state -> Bool]
	walk = |machine, bytes| strict(walk_path(machine, bytes))

	## Follow a path given as events, checking that each one is enabled when
	## its turn comes. Paste the trace from a failed [`check`](#Model.check) or a
	## fuzzer's finding here to keep it as an ordinary `expect`.
	##
	## ```roc
	## expect Model.replay(counter, [Up, Up, Up]).reached == ["reaches three"]
	## expect Model.replay(counter, [Up, Down, Down]).verdict == Disabled({ at: 2 })
	## ```
	replay : Machine(state, event), List(event) -> Run(state, event)
		where [state.is_eq : state, state -> Bool, event.is_eq : event, event -> Bool]
	replay = |machine, trace| strict(
		drive(
			machine,
			trace,
			|state, event, at| {
				if ((machine.enabled)(state).contains(event)) Take({ event, listed: Bool.True, among: 0 }) else Refuse(at)
			},
		),
	)

	## What happened along a path of events applied as given.
	##
	## As [`Run`](#Model.Run), and besides: `unreached` names every goal the
	## path did not meet, in the order the rules are written, and `disabled`
	## holds the index of each event that `enabled` did not list when its
	## turn came. Those were applied all the same, so a rule that failed
	## after one may be the path's fault and not the machine's.
	Applied(state, event) : {
		trace : List(event),
		state : state,
		reached : List(Str),
		unreached : List(Str),
		disabled : List(U64),
		verdict : [Completed, Violated({ rule : Str }), Deadlock({ rule : Str })],
	}

	## Follow a path given as events without asking whether each one is
	## enabled: `step` is called with every event in turn, and the rules
	## are checked as it goes. Use it to grade a path made elsewhere against
	## a machine's rules and goals: the schedule of an existing test, or the
	## events a fuzz target decodes from its input. The machine then needs
	## no `enabled` wide enough to list every event such a path may use.
	##
	## Because `enabled` is not consulted first, `step` must accept whatever
	## the path holds.
	##
	## ```roc
	## # At 3 only `Down` is enabled. The fourth `Up` is applied all the same.
	## expect Model.apply(counter, [Up, Up, Up, Up]) == {
	## 	trace: [Up, Up, Up, Up],
	## 	state: 4,
	## 	reached: ["reaches three"],
	## 	unreached: [],
	## 	disabled: [3],
	## 	verdict: Violated({ rule: "never above three" }),
	## }
	## ```
	apply : Machine(state, event), List(event) -> Applied(state, event)
		where [state.is_eq : state, state -> Bool, event.is_eq : event, event -> Bool]
	apply = |machine, path| {
		ran = drive(machine, path, |state, event, _| Take({ event, listed: (machine.enabled)(state).contains(event), among: 0 }))
		rules = sorted(machine.rules)
		{
			trace: ran.trace,
			state: ran.state,
			reached: ran.reached,
			unreached: waiting(rules.goals, rules.step_goals).drop_if(|name| ran.reached.contains(name)),
			disabled: ran.disabled,
			verdict: ran.verdict,
		}
	}

	## What [`check_trace`](#Model.check_trace) concluded about a list of
	## events, or [`check_recording`](#Model.check_recording) about a
	## recording. `at` is the index of an event in the list, counted from zero.
	##
	## - `Accepted`: every event was allowed, no rule broke, and the run
	##   ended where it may. `state` is where it ended. `reached` names the
	##   goals met and `unreached` the others, both in the order their rules
	##   are written, so that together they are [`goals`](#Model.goals).
	## - `Violated`: the event at `at` broke `rule`: a `step_always` rule on
	##   the step from `before` to `after`, or an `always` rule in `after`.
	## - `ViolatedAtStart`: the machine's `init` breaks this `always` rule, so
	##   no event was read. The machine is wrong, not the recording.
	## - `Refused`: `allows` refused the event at `at` in `state`, and `why`
	##   is the reason it gave.
	## - `Unfinished`: the events ran out in `state`, where `finished` is
	##   false.
	##
	## Only a recording gives the last two, and the machine saw none of its
	## events:
	##
	## - `Incomplete`: the recording says it is not the whole run. `lost` is
	##   the number of records the recorder dropped, and `ended` is false
	##   when the run's last record is missing.
	## - `Unreadable`: the recording cannot be checked, for the reason given:
	##   it does not state its integrity, it was made at a setting the
	##   machine cannot use, a row is not what `decode` reads, or it holds no
	##   events.
	##
	## ```roc
	## expect Model.check_trace(counter, checks, [Up, Down]).is_accepted()
	## ```
	TraceVerdict(state, event) := [
		Accepted({ state : state, reached : List(Str), unreached : List(Str) }),
		Violated({ rule : Str, at : U64, event : event, before : state, after : state }),
		ViolatedAtStart({ rule : Str, state : state }),
		Refused({ at : U64, event : event, state : state, why : Str }),
		Unfinished({ state : state }),
		Incomplete({ lost : U64, ended : Bool }),
		Unreadable(Str),
	].{

		## Compare two trace verdicts for equality.
		is_eq : _

		## Whether the run was `Accepted`. An accepted run can still have
		## reached none of the machine's goals: read `reached`.
		is_accepted : TraceVerdict(state, event) -> Bool
		is_accepted = |verdict| match verdict {
			Accepted(_) => Bool.True
			_ => Bool.False
		}
	}

	## Check a recorded run: the events a program was seen to take, in order,
	## against a machine that says which runs are allowed.
	##
	## A search asks `enabled` for the events of a small world. A recording
	## holds ids and sizes from ranges too wide to list, so this asks two
	## questions instead. `allows` says whether an event may happen in a state:
	## `Ok({})` when it may, and otherwise `Err` with the reason, which the
	## `Refused` verdict carries as `why`. It is asked before `step` is called
	## with the event. `finished` says whether a run may stop in a state, and
	## is asked once, when the events run out.
	## Have `finished` require the record that ends a run, so that a recording
	## cut short is `Unfinished` and an empty one cannot pass.
	##
	## Every `always` rule is checked in `init` and in the state after each
	## event, and every `step_always` rule on each step. The first failure
	## ends the check. `sometimes` and `step_sometimes` goals are reported as
	## `reached` or `unreached` and never fail a run. The other kinds of rule
	## say nothing about one finite recording and are ignored: `at_rest`
	## (where a recording may stop is `finished`'s question), and
	## `always_reachable`, `eventually`, `leads_to` and the fairness rules
	## (only a search checks those). `enabled` is not asked.
	##
	## ```roc
	## checks = { allows: Model.allows_enabled(counter), finished: |n| n == 0 }
	##
	## expect Model.check_trace(counter, checks, [Up, Up, Up, Down, Down, Down]) == Accepted({ state: 0, reached: ["reaches three"], unreached: [] })
	## expect Model.check_trace(counter, checks, [Up, Down, Down]) == Refused({ at: 2, event: Down, state: 0, why: "not among the events enabled here" })
	## expect Model.check_trace(counter, checks, [Up, Up]) == Unfinished({ state: 2 })
	## ```
	check_trace : Machine(state, event), { allows : state, event -> Try({}, Str), finished : state -> Bool }, List(event) -> TraceVerdict(state, event)
	check_trace = |machine, checks, events| check_trace_from(machine, machine.init, checks, events)

	## Like [`check_trace`](#Model.check_trace), starting from an explicit
	## snapshot state instead of `machine.init`.
	check_trace_from : Machine(state, event), state, { allows : state, event -> Try({}, Str), finished : state -> Bool }, List(event) -> TraceVerdict(state, event)
	check_trace_from = |machine, start_state, { allows, finished }, events| {
		rules = sorted(machine.rules)
		var $state = start_state
		match first_broken(rules.always, $state) {
			Broken(rule) => {
				return ViolatedAtStart({ rule, state: $state })
			}
			Fine => {}
		}
		var $reached = reached(rules.goals, $state, [])
		var $at = 0.U64
		for event in events {
			match allows($state, event) {
				Err(why) => {
					return Refused({ at: $at, event, state: $state, why })
				}
				Ok(_) => {}
			}
			step = { before: $state, event, after: (machine.step)($state, event) }
			broken = match first_broken(rules.always, step.after) {
				Fine => first_broken(rules.step_always, step)
				Broken(rule) => Broken(rule)
			}
			match broken {
				Broken(rule) => {
					return Violated({ rule, at: $at, event, before: step.before, after: step.after })
				}
				Fine => {}
			}
			$reached = reached(rules.step_goals, step, reached(rules.goals, step.after, $reached))
			$state = step.after
			$at = $at + 1
		}
		if finished($state) {
			met = $reached
			goals_in_order = waiting(rules.goals, rules.step_goals)
			Accepted({ state: $state, reached: goals_in_order.keep_if(|name| met.contains(name)), unreached: goals_in_order.drop_if(|name| met.contains(name)) })
		} else {
			Unfinished({ state: $state })
		}
	}

	## Steps of a machine that a recorder cannot see, such as a message lost on
	## the network. [`hidden_steps`](#Model.hidden_steps) makes the `hidden` of
	## a [`TraceTarget`](#Model.TraceTarget) from one.
	##
	## - `events` lists the hidden events that can happen in a state. It is
	##   their only guard: `allows` is not asked about them. List as few as
	##   you can, each only where it can happen. An event that is always
	##   possible, or that can lead to any state, explains any recording.
	## - `max_states` is the most states the run may be in at one time.
	## - `max_steps` is the most hidden steps between two recorded events.
	##
	## Reaching either limit leaves the recording undecided. It is then
	## neither accepted nor rejected.
	HiddenSteps(state, event) := {
		events : state -> List(event),
		max_states : U64 ?? 1000,
		max_steps : U64 ?? 10,
	}

	## Whether a [`TraceTarget`](#Model.TraceTarget) looks for steps that the
	## recorder could not see. Make one with
	## [`hidden_steps`](#Model.hidden_steps).
	Hidden(state, event) := [
		AllRecorded,
		Hidden({ events : state -> List(event), max_states : U64, max_steps : U64, improve : List(PossibleState(state)), List(PossibleState(state)), U64 -> { known : List(PossibleState(state)), changed : List(PossibleState(state)), full : Bool } }),
	]

	## A state the run may be in, with the fewest hidden steps that lead to it
	## and the goals that every such shortest way reached.
	PossibleState(state) : { state : state, hidden : U64, reached : List(Str) }

	## Let a recording be explained with steps that it does not hold.
	##
	## ```roc
	## losses : Model.Hidden(State, Event)
	## losses = Model.hidden_steps({ events: |state| state.in_flight.map(|id| Lose(id)) })
	## ```
	##
	## Write the type of the result, as here: the function in `events` needs it.
	hidden_steps : HiddenSteps(state, event) -> Hidden(state, event)
		where [state.is_eq : state, state -> Bool, state.to_hash : state, Hasher -> Hasher]
	hidden_steps = |{ events, max_states, max_steps }| Hidden({ events, max_states, max_steps, improve: improve_possible })

	## What [`check_trace_hidden`](#Model.check_trace_hidden) concluded.
	##
	## - `Explained`: the machine allows the run. `hidden_steps` is the fewest
	##   hidden steps that any explanation needs, and 0 when the recording
	##   needs none. `without` is the verdict of
	##   [`check_trace`](#Model.check_trace) on the recorded events alone: when
	##   it is not `Accepted`, only the hidden steps excuse the run. `states`
	##   is the most states the run may have been in at one time. `reached`
	##   names the goals that every explanation with the fewest hidden steps
	##   reaches.
	## - `Refuted`: every explanation ends in a broken rule, a refused event or
	##   an unfinished state. `verdict` is where the explanations that got
	##   farthest end, for the one with the fewest hidden steps, and `states`
	##   is how many states were tried there.
	## - `Undecided`: a limit was reached before the recorded event `at`, or
	##   after the last one when `at` is their number.
	HiddenVerdict(state, event) := [
		Explained({ hidden_steps : U64, states : U64, state : state, reached : List(Str), unreached : List(Str), without : TraceVerdict(state, event) }),
		Refuted({ verdict : TraceVerdict(state, event), states : U64 }),
		Undecided({ at : U64, limit : [MaxStates(U64), MaxSteps(U64)] }),
	].{

		## Compare two verdicts for equality.
		is_eq : _
	}

	## [`check_trace`](#Model.check_trace) for a run with steps that the
	## recorder could not see. Before each recorded event, and after the last,
	## the run may take hidden steps, so it may be in one of several states.
	##
	## Rules are checked in every one of those states and on every step,
	## hidden ones too. An explanation that breaks a rule is dropped, because
	## the run may not have gone that way. The program is refuted only when no
	## explanation is left.
	##
	## ```roc
	## Model.check_trace_hidden(link, { allows, finished, hidden: Model.hidden_steps({ events }) }, [Send(1), Send(1), Deliver(1)])
	## ```
	check_trace_hidden : Machine(state, event), { allows : state, event -> Try({}, Str), finished : state -> Bool, hidden : Hidden(state, event) }, List(event) -> HiddenVerdict(state, event)
	check_trace_hidden = |machine, checks, events| explain_hidden(machine, machine.init, checks, events)

	## An `allows` for [`check_trace`](#Model.check_trace) that asks the
	## machine's `enabled`: an event is allowed in a state when `enabled`
	## lists it there, and refused with the same reason everywhere else. Use
	## it when the recorded events come from the small world `enabled` lists.
	## A recording with ids or sizes outside that world needs an `allows` of
	## its own, which can also give a reason for each refusal.
	##
	## ```roc
	## expect Model.allows_enabled(counter)(0, Up) == Ok({})
	## expect Model.allows_enabled(counter)(0, Down) == Err("not among the events enabled here")
	## ```
	allows_enabled : Machine(state, event) -> (state, event -> Try({}, Str))
		where [event.is_eq : event, event -> Bool]
	allows_enabled = |machine| {
		enabled = machine.enabled
		|state, event| if (enabled(state).contains(event)) Ok({}) else Err("not among the events enabled here")
	}

	## What [`step_from`](#Model.step_from) concluded about one step from a given state.
	##
	## - `Outside`: the state itself breaks this `always` rule, so it says nothing. A fuzz target rejects it.
	## - `Preserved`: each of the `events` enabled events was a step that keeps
	##   every `step_always` rule, into a state that keeps every `always` rule.
	##   `reached` names the goals met by the state, by one of those steps or
	##   by a state one led to.
	## - `Broken`: after `event`, this `always` rule fails, or the step itself breaks this `step_always` rule.
	## - `Stuck`: the state satisfies every `always` rule but is at rest where its `at_rest` rule forbids.
	StepVerdict(event) : [Outside({ rule : Str }), Preserved({ events : U64, reached : List(Str) }), Broken({ rule : Str, event : event }), Stuck({ rule : Str })]

	## Start from any state at all, reachable or not, and take each enabled
	## event once.
	##
	## If the rules hold in `init`, and no rule-satisfying state can break them
	## in one step, then they hold in every reachable state, however far away.
	## This is the induction step of a proof by induction, and `init` is the
	## base case; a rule set that passes is an inductive invariant.
	## So feed this states from a generator instead of walking to them: a state
	## one step short of a sequence-number wrap is as easy to generate as an
	## empty one.
	##
	## A `Broken` or `Stuck` answer is not yet a bug. Either the state is
	## reachable and it is one, or it is not and the rules are too weak to rule
	## it out: add the missing `always` rule and run again. The rules are strong
	## enough when this only ever answers `Outside` or `Preserved`.
	##
	## ```roc
	## expect Model.step_from(counter, 2) == Preserved({ events: 2, reached: ["reaches three"] })
	## expect Model.step_from(counter, 7) == Outside({ rule: "never above three" })
	## ```
	step_from : Machine(state, event), state -> StepVerdict(event)
		where [state.is_eq : state, state -> Bool]
	step_from = |machine, state| step_report(machine, state).verdict

	## Walks from `init` as a fuzz target. The fuzzer's bytes are the input,
	## each one choosing among the enabled events ([`walk`](#Model.walk)), so
	## no input is rejected and the minimiser shortens the trace by deleting
	## bytes. `show` prints the trace taken, the state it ended in and the
	## verdict. Bound the walk's length with the runner's `--max-input-size`.
	##
	## A byte tells 256 events apart. When a state enables more, the result of
	## the run says so, because the rest were never tried from there. Use
	## [`apply_target`](#Model.apply_target) for such a machine.
	##
	## ```roc
	## target = Model.walk_target({
	## 	name: "counter",
	## 	machine: counter,
	## 	examples: [Model.walk_example(counter, { name: "up to three", revision: "1", trace: [Up, Up, Up] })],
	## })
	## ```
	##
	## `examples` are inputs, checked on every run and added to the corpus.
	## [`walk_example`](#Model.walk_example) makes one from a trace, such as a
	## witness from [`explore`](#Model.explore), and the `Fuzz.saved`
	## declaration that the runner's `retain` prints goes in the same list.
	##
	## When the code under test crashes on a walk, `show` crashes with it,
	## because it has to take the walk to know the trace. Use
	## [`apply_target`](#Model.apply_target) where that matters: its `show`
	## prints the path without running it.
	walk_target : { name : Str, machine : Machine(state, event), examples : List(Fuzz.Example(List(U8))) } -> Target
		where [state.is_eq : state, state -> Bool, event.is_eq : event, event -> Bool]
	walk_target = |{ name, machine, examples }| Fuzz.target_with!({
		name,
		examples,
		generator: Fuzz.raw_bytes,
		test!: |bytes| {
			run = walk_run_with_diagnostic!(machine, bytes, Telemetry.diagnostic_mode!())
			fuzz_coverage!(Walk, run.trace.len())
			match run.verdict {
				Completed => kept!(run.reached)
				verdict => {
					# A verdict names its rule, and holds no value of the input.
					Telemetry.failed_check!(Str.inspect(verdict))
					crash "${Str.inspect(verdict)} after ${Str.inspect(run.trace)}"
				}
			}
		},
		show: |bytes| Str.inspect(walk(machine, bytes)),
	}).with_goals(goals(machine))

	## An example for a [`walk_target`](#Model.walk_target): the input that
	## makes [`walk`](#Model.walk) take exactly this trace. The bytes are
	## worked out when the runner prepares its examples, and an event that is
	## not enabled when its turn comes, or is not among the first 256 that
	## are, fails that preparation and names the event.
	walk_example : Machine(state, event), { name : Str, revision : Str, trace : List(event) } -> Fuzz.Example(List(U8))
		where [event.is_eq : event, event -> Bool]
	walk_example = |machine, { name, revision, trace }| Fuzz.example({
		name,
		revision,
		make: || match walk_bytes(machine, trace) {
			Ok(bytes) => bytes
			Err(Disabled(stopped)) => crash "example ${name}: event ${stopped.at.to_str()} of its trace is not enabled"
			Err(BeyondByte(stopped)) => crash "example ${name}: event ${stopped.at.to_str()} of its trace is enabled, but is not among the first 256 enabled events, which are all that a byte can choose. Use an `apply_target` for it"
		},
	})

	## A path from `init` made by `decode` from the fuzzer's bytes and applied
	## as it comes ([`apply`](#Model.apply)), as a fuzz target: the machine's
	## `enabled` is not asked whether each event is enabled, so the events
	## can be drawn from a space far too wide to list. `decode` must be total,
	## so that no input is rejected, and should turn a prefix of the bytes
	## into a prefix of the path, so that the minimiser shortens the trace.
	##
	## `examples` are inputs: bytes that `decode` turns into the paths to
	## check on every run. A `Fuzz.saved` declaration that the runner's
	## `retain` prints goes here as it is.
	##
	## ```roc
	## target = Model.apply_target({
	## 	name: "index",
	## 	machine: Index.machine,
	## 	decode: Index.path,
	## 	examples: [Fuzz.saved({ name: "fork-at-bit-32", revision: "1", bytes: [2, 0, 0, 0, 0, 32] })],
	## })
	## ```
	##
	## `show` prints the decoded path and does not run it. The path is in the
	## input, so when the code under test crashes on it, `show` still prints
	## the trace that led there: the last event of the minimised input is
	## the one that crashed. `TARGET replay` names the goals an input reaches.
	apply_target : { name : Str, machine : Machine(state, event), decode : List(U8) -> List(event), examples : List(Fuzz.Example(List(U8))) } -> Target
		where [state.is_eq : state, state -> Bool, event.is_eq : event, event -> Bool]
	apply_target = |{ name, machine, decode, examples }| Fuzz.target_with!({
		name,
		examples,
		generator: Fuzz.raw_bytes,
		test!: |bytes| {
			# The runner adds up the goals of a campaign, so an input says only
			# what it reached, and asks nothing of `enabled`.
			run = drive(machine, decode(bytes), |_, event, _| Take({ event, listed: Bool.True, among: 0 }))
			fuzz_coverage!(Apply, run.trace.len())
			match run.verdict {
				Completed => kept!(run.reached)
				verdict => {
					# A verdict names its rule, and holds no value of the input.
					Telemetry.failed_check!(Str.inspect(verdict))
					crash "${Str.inspect(verdict)} after ${Str.inspect(run.trace)}"
				}
			}
		},
		show: |bytes| Str.inspect(decode(bytes)),
	}).with_goals(goals(machine))

	## What [`check_recording`](#Model.check_recording) and
	## [`trace_target`](#Model.trace_target) check a recording with.
	##
	## - `needs` says which settings the machine can use. Each entry names a
	##   key of the recording's `meta` and the values the machine accepts
	##   for it, such as `("detail", ["debug"])` for a machine that reads
	##   records only the debug level holds. A recording made at another
	##   value, or one that does not state the key, is `Unreadable`. Write
	##   `needs: []` for a machine that reads the same records at every
	##   setting.
	## - `decode` turns the recording's rows into events, or says why it
	##   cannot. `rows` holds one `row` for each row of the query, in order,
	##   and `meta` holds the recording's `trace_meta` values by key. An
	##   `Err`, and an empty list of events, make the recording
	##   `Unreadable`. [`map_rows`](#Model.map_rows) names the row in an
	##   error.
	## - `allows` and `finished` are those of [`check_trace`](#Model.check_trace).
	## - `name` and `examples` are the target's. `examples` are recordings to
	##   check on every run of `TARGET check`, each one a run the machine
	##   accepts. Embed a file's bytes with
	##   `import "recordings/run.recording" as run : List(U8)` and declare them
	##   with `Fuzz.saved({ name: "a full run", revision: "1", bytes: run })`.
	##
	## - `hidden` names steps of the machine that the recorder cannot see; see
	##   [`hidden_steps`](#Model.hidden_steps). Leave it out when every step
	##   is recorded.
	## - `snapshot_sync` starts from a state read from row 1 instead of `init`;
	##   see [`trace_target_from_snapshot`](#Model.trace_target_from_snapshot).
	##
	## `row` is a record whose fields name the columns the query selects.
	## Columns the record does not name are skipped. Each field's type says
	## what the column holds:
	##
	## - `INTEGER` reads into any integer type that the value fits, into
	##   `Bool` when it is 0 or 1, and into `F64` or `Dec` when that is exact.
	## - `REAL` reads into `F64`, `F32` or `Dec`.
	## - `TEXT` reads into `Str`.
	## - `BLOB` reads into `List(U8)`.
	## - A column that can be `NULL` has the type `Try(a, [Null])`.
	##
	## ```roc
	## Row : { seq : U64, name : Str, id : Try(U64, [Null]), took : F64, payload : List(U8) }
	## ```
	##
	## A value the app encoded, such as an event's payload, arrives as the
	## `Str` or `List(U8)` its column holds. `decode` reads it with the
	## format the platform wrote it in.
	##
	## A value used in two places needs its type written, because `examples`
	## may be left out only where the type is known:
	##
	## ```roc
	## config : Model.TraceTarget(State, Event, Row)
	## config = { name: "job lifecycle", machine, needs: [], decode, allows, finished }
	## ```
	TraceTarget(state, event, row) := {
		name : Str,
		machine : Machine(state, event),
		needs : List((Str, List(Str))),
		decode : { meta : Dict(Str, Str), rows : List(row) } -> Try(List(event), Str),
		allows : state, event -> Try({}, Str),
		finished : state -> Bool,
		examples : List(Fuzz.Example(List(U8))) ?? [],
		snapshot_sync : SnapshotSync(state, row) ?? FromInit,
		hidden : Hidden(state, event) ?? AllRecorded,
	}

	## Type-only name for a recording row's codec marker. Roc resolves this
	## through `parser_for` derivation; applications need no codec value.
	RowFormat : Recording.Format

	## Type-only name for a recording row parser cursor. Normal rows opt in with
	## `parser_for : _` rather than constructing or manipulating a cursor.
	RowState : Recording.State

	## Error reported when a recording row cannot be decoded into the target
	## record type.
	RowProblem : Recording.Problem

	## A type a recording's rows are read into: a record whose fields name
	## columns, as [`TraceTarget`](#Model.TraceTarget) describes. A record of
	## your own made with `:=` opts in with `parser_for : _`.
	a.Columns : where [a.parser_for : RowFormat -> (RowState -> Try({ value : a, rest : RowState }, RowProblem))]

	## Check a recording: the bytes `TARGET validate` saves for one recorded
	## run. A recording states its own integrity ahead of its rows: how many
	## records the source holds, how many its recorder lost, whether the run
	## ended, how many rows follow, and the settings it was made at.
	## `TARGET show FILE` prints a recording.
	##
	## What it states is read before any row. The machine sees the events,
	## and the verdict is [`check_trace`](#Model.check_trace)'s, only when
	## all of this holds, checked in this order:
	##
	## - The recording states its integrity. Bytes that do not are
	##   `Unreadable`: nothing says whether they are the whole run.
	## - It lost no record and the run ended. Otherwise the verdict is
	##   `Incomplete`, because a lost record can be the one that broke a
	##   rule.
	## - Its `meta` has an accepted value for every key in `needs`.
	## - Every row reads into `row`, there is at least one, and there are as
	##   many as the recording counts. A file that lost a row after it was
	##   saved is `Unreadable`.
	## - `decode` returns at least one event. A run with no events breaks no
	##   rule, so it is `Unreadable` and never `Accepted`.
	##
	## ```roc
	## import "recordings/refused.recording" as refused : List(U8)
	##
	## expect Model.check_recording(config, refused) == Refused({ at: 2, event: Down, state: 0, why: "not among the events enabled here" })
	## ```
	##
	## A row that does not read into `row` is named with its column and what
	## the column holds, counting rows from 1:
	##
	## ```text
	## row 12, column id: expected U64, found TEXT "7"
	## row 3, column id: expected U64, found NULL; a column that can be NULL has the type Try(U64, [Null])
	## row 1, column tries: expected U8, found INTEGER 256
	## the query selects no column named outcome; it selects seq, name, id
	## ```
	check_recording : TraceTarget(state, event, row), List(U8) -> TraceVerdict(state, event)
		where [row.Columns]
	check_recording = |config, bytes| recorded(config, bytes).verdict

	## A recording as a target's input: [`check_recording`](#Model.check_recording)
	## as a target. `TARGET validate DATABASE --query-file=FILE` gives the
	## verdict for the rows a query selects, and `TARGET replay FILE` for a
	## recording it saved.
	##
	## ```roc
	## target = Model.trace_target({ name: "job lifecycle", machine, needs: [], decode, allows, finished })
	## ```
	##
	## A recording that is not `Accepted` fails the target, and the failure
	## is one line that begins with what kind it is:
	##
	## ```text
	## recording incomplete: lost 3 of 679 records
	## recording incomplete: the run did not end
	## recording unreadable: the recording's detail is "default", and this machine needs "debug"
	## recording rejected: Violated({ rule: "never above three", at: 3 }) of 5 events; event 3: Up; before: 3; after: 4
	## recording rejected: Refused({ at: 2, why: "not among the events enabled here" }) of 4 events; event 2: Down; state: 0
	## recording rejected: Unfinished after 2 events; state: 2
	## ```
	##
	## A rejection gives the verdict with the index of the event and the rule
	## broken or the reason for a refusal, the number of events decoded, then
	## the event and the machine's state around it. The events before the
	## one named are not printed.
	##
	## The runner writes that line to `run.log` in the report directory it
	## names, and `--agent` prints it. `TARGET show FILE` prints what the
	## recording states, the verdict, every row with its number and every
	## decoded event with its index. For an accepted recording the verdict's
	## line names the goals it did not reach.
	##
	## With `hidden`, a recording that reached a limit is inconclusive and
	## fails nothing. [`check_recording`](#Model.check_recording) gives it as
	## `Unreadable`, with the reason.
	##
	## The machine's goals are declared to the runner as they are for
	## [`apply_target`](#Model.apply_target), so `replay` names the goals an
	## accepted recording reached, and `check` grades them over the
	## `examples`. A campaign is not this target's use: bytes a fuzzer makes
	## are an unreadable recording, and so a finding. The target says so to
	## the runner, which refuses `run`, `explore`, `minimize` and
	## `reduce-corpus` for it and names `validate`, `replay`, `show` and
	## `check`.
	trace_target : TraceTarget(state, event, row) -> Target
		where [row.Columns]
	trace_target = |config| {
		machine = config.machine
		Fuzz.target_with!({
			name: config.name,
			examples: config.examples,
			generator: Fuzz.raw_bytes,
			test!: |bytes| {
				found = recorded(config, bytes)
				match found.verdict {
					Accepted(run) => {
						fuzz_coverage!(Apply, found.events.len())
						trace_facts!(found)
						kept!(run.reached)
					}
					refused => match found.explained {
						Unsettled(_) => {
							trace_facts!(found)
							Fuzz.reject
						}
						_ => crash rejection_text(refused, found)
					}
				}
			},
			show: |bytes| recording_listing(recorded(config, bytes), bytes),
		}).with_goals(goals(machine)).as_trace()
	}

	## Turn each row into an event, for a `decode` that reads one row at a
	## time. An error is given the number of its row, counting from 1 as
	## `TARGET show FILE` does:
	##
	## ```roc
	## decode = |{ meta: _, rows }| Model.map_rows(rows, |row| match row.op {
	## 	"up" => Ok(Up)
	## 	"down" => Ok(Down)
	## 	other => Err("unknown op ${other}")
	## })
	## ```
	##
	## The third row with the op `left` gives `Err("row 3: unknown op left")`.
	map_rows : List(row), (row -> Try(event, Str)) -> Try(List(event), Str)
	map_rows = |rows, event_of| {
		var $events = List.with_capacity(rows.len())
		var $number = 0.U64
		for row in rows {
			$number = $number + 1
			match event_of(row) {
				Ok(event) => {
					$events = $events.append(event)
				}
				Err(problem) => {
					return Err("row ${$number.to_str()}: ${problem}")
				}
			}
		}
		Ok($events)
	}

	## Build lazy `Fuzz.Example(List(U8))` seeds from goal witness traces in
	## an exploration `Report`. Crashes during example preparation if a named
	## goal was not reached or its trace contains a disabled event.
	seed_examples : Machine(state, event), Report(event), List(Str) -> List(Fuzz.Example(List(U8)))
		where [event.is_eq : event, event -> Bool]
	seed_examples = |machine, report, goal_names| goal_names.map(
		|name| Fuzz.example({
			name,
			revision: "1",
			make: || match witness(report, name) {
				Err(NotReached) => crash "Model.seed_examples: goal \"${name}\" was not reached"
				Ok(trace) => match walk_bytes(machine, trace) {
					Ok(bytes) => bytes
					Err(Disabled(stopped)) => crash "Model.seed_examples: goal \"${name}\": event ${stopped.at.to_str()} of its trace is not enabled"
					Err(BeyondByte(stopped)) => crash "Model.seed_examples: goal \"${name}\": event ${stopped.at.to_str()} of its trace is enabled, but is not among the first 256 enabled events, which are all that a byte can choose. Use an `apply_target` for it"
				}
			},
		}),
	)

	## Row schema emitted by [`from_itf`](#Model.from_itf) and
	## `TARGET validate --format=itf`.
	ItfRow : { seq : U64, state : Str, state_meta : Try(Str, [Null]), in_loop : Bool }

	## Convert a Quint ADR-015 `.itf.json` document into canonical sorted-key
	## `Recording` JSONL bytes matching `src/trace_validate.zig`.
	from_itf : Str -> Try(List(U8), Str)
	from_itf = |text| Recording.from_itf(text)

	## Parse an ADR-015 `#bigint` string (`^-?[0-9]+$`) into `I128` without
	## floating-point conversion.
	itf_bigint_i128 : Str -> Try(I128, [InvalidBigInt, OutOfRange])
	itf_bigint_i128 = |text| Recording.parse_itf_bigint(text)

	## Parse an ADR-015 `#bigint` string (`^[0-9]+$`) into `U64` without
	## floating-point conversion.
	itf_bigint_u64 : Str -> Try(U64, [InvalidBigInt, OutOfRange])
	itf_bigint_u64 = |text| Recording.parse_itf_bigint_u64(text)

	## Event pairing an action with the observed output produced by the SUT.
	ObservedEvent(action, output) : { action : action, observed : output }

	## Settings for [`observed_machine`](#Model.observed_machine).
	ObservedStepConfig(state, action, output) : {
		init : state,
		enabled : state -> List(ObservedEvent(action, output)),
		step : state, action -> state,
		expected : state, action -> output,
		equivalent : output, output -> Bool,
		rules : List(Rule(state, action, Bool)),
	}

	## Build a two-sided checking machine without expanding the state type:
	## every step checks `equivalent(expected(before, action), observed)`
	## alongside the lifted `rules`.
	observed_machine : ObservedStepConfig(state, action, output) -> Machine(state, ObservedEvent(action, output))
	observed_machine = |cfg| {
		step_fn = cfg.step
		expected_fn = cfg.expected
		equiv_fn = cfg.equivalent
		obs_rule = Model.step_always(
			"observed output matches model",
			|{ before, event, after: _ }| equiv_fn(expected_fn(before, event.action), event.observed),
		)
		{
			init: cfg.init,
			enabled: cfg.enabled,
			step: |state, ev| step_fn(state, ev.action),
			rules: [obs_rule].concat(cfg.rules.map(lift_observed_rule)),
		}
	}

	## Replay `events` against `machine` and summarize action label counts,
	## reached/unreached goals, and whether the pass was vacuous (declared
	## goals non-empty and none reached).
	trace_coverage : Machine(state, event), List(event), (event -> Str) -> { actions : Dict(Str, U64), reached : List(Str), unreached : List(Str), vacuous_pass : Bool }
	trace_coverage = |machine, events, label| {
		rules = sorted(machine.rules)
		var $state = machine.init
		var $reached = reached(rules.goals, $state, [])
		var $actions = Dict.empty()
		for event in events {
			name = label(event)
			prev = $actions.get(name) ?? 0
			$actions = $actions.insert(name, prev + 1)
			step = { before: $state, event, after: (machine.step)($state, event) }
			$reached = reached(rules.step_goals, step, reached(rules.goals, step.after, $reached))
			$state = step.after
		}
		goals_in_order = waiting(rules.goals, rules.step_goals)
		met = $reached
		hit = goals_in_order.keep_if(|name| met.contains(name))
		missed = goals_in_order.drop_if(|name| met.contains(name))
		{
			actions: $actions,
			reached: hit,
			unreached: missed,
			vacuous_pass: !goals_in_order.is_empty() and hit.is_empty(),
		}
	}

	## Whether a `TraceTarget` starts from `machine.init` or from row 1 of
	## the recording via `sync_from_snapshot`.
	SnapshotSync(state, row) := [FromInit, FromSnapshot(row -> Try(state, Str))]

	## Settings for [`trace_target_from_snapshot`](#Model.trace_target_from_snapshot).
	TraceSnapshotSpec(state, event, row) : {
		name : Str,
		machine : Machine(state, event),
		needs : List((Str, List(Str))),
		sync_from_snapshot : row -> Try(state, Str),
		decode : { meta : Dict(Str, Str), rows : List(row) } -> Try(List(event), Str),
		allows : state, event -> Try({}, Str),
		finished : state -> Bool,
		examples : List(Fuzz.Example(List(U8))),
	}

	## Build a trace target for rolling logs whose row 1 carries a state
	## snapshot. Invariants hold relative to row 1; reachability from
	## `machine.init` is not checked.
	trace_target_from_snapshot : TraceSnapshotSpec(state, event, row) -> Target
		where [row.Columns]
	trace_target_from_snapshot = |spec| {
		sync_fn = spec.sync_from_snapshot
		trace_target({
			name: spec.name,
			machine: spec.machine,
			needs: spec.needs,
			decode: spec.decode,
			allows: spec.allows,
			finished: spec.finished,
			examples: spec.examples,
			snapshot_sync: FromSnapshot(sync_fn),
		})
	}

	## Nominal wrapper pairing an SUT state with its lifted and reference
	## views. Equality and hashing inspect only `ref` and `lifted`, so callers
	## never rely on `sut.is_eq` or `sut.to_hash`.
	RefState(sut, ref) := { sut : sut, lifted : ref, ref : ref }.{

		## Compare two paired states by their `ref` and `lifted` projections,
		## ignoring the raw `sut` value.
		is_eq : RefState(sut, ref), RefState(sut, ref) -> Bool
			where [ref.is_eq : ref, ref -> Bool]
		is_eq = |RefState.(a), RefState.(b)| a.ref == b.ref and a.lifted == b.lifted

		## Hash a paired state using only its `ref` and `lifted` projections.
		to_hash : RefState(sut, ref), Hasher -> Hasher
			where [ref.to_hash : ref, Hasher -> Hasher]
		to_hash = |RefState.(s), hasher| s.lifted.to_hash(s.ref.to_hash(hasher))
	}

	## Settings for [`reference_machine`](#Model.reference_machine).
	ReferenceMachineSpec(sut, ref, event, obs) : {
		init_sut : sut,
		init_reference : ref,
		enabled : ref -> List(event),
		step_sut : sut, event -> sut,
		step_reference : ref, event -> ref,
		lift : sut -> ref,
		states_equivalent : ref, ref -> Bool,
		observe_sut : sut, event -> obs,
		observe_reference : ref, event -> obs,
		obs_equivalent : obs, obs -> Bool,
		rules : List(Rule(ref, event, Bool)),
	}

	## Build a differential model machine that never touches `sut.is_eq`.
	## Prepends invariants asserting lifted SUT state equivalence and
	## pre-step observed output equivalence.
	reference_machine : ReferenceMachineSpec(sut, ref, event, obs) -> Machine(RefState(sut, ref), event)
	reference_machine = |cfg| {
		enabled_fn = cfg.enabled
		step_sut = cfg.step_sut
		step_ref = cfg.step_reference
		lift_fn = cfg.lift
		states_eq = cfg.states_equivalent
		obs_sut = cfg.observe_sut
		obs_ref = cfg.observe_reference
		obs_eq = cfg.obs_equivalent
		state_rule = Model.always(
			"lifted SUT state matches reference",
			|RefState.(s)| states_eq(s.lifted, s.ref),
		)
		obs_rule = Model.step_always(
			"observed SUT output matches reference",
			|{ before: RefState.(b), event, after: _ }| obs_eq(obs_sut(b.sut, event), obs_ref(b.ref, event)),
		)
		{
			init: RefState.{ sut: cfg.init_sut, lifted: lift_fn(cfg.init_sut), ref: cfg.init_reference },
			enabled: |RefState.(s)| enabled_fn(s.ref),
			step: |RefState.(s), event| {
				next_sut = step_sut(s.sut, event)
				next_ref = step_ref(s.ref, event)
				RefState.{ sut: next_sut, lifted: lift_fn(next_sut), ref: next_ref }
			},
			rules: [state_rule, obs_rule].concat(cfg.rules.map(lift_ref_rule)),
		}
	}

	## One step from a generated state as a fuzz target:
	## [`step_from`](#Model.step_from) on whatever `generator` makes. A state
	## that already breaks an `always` rule is rejected, so the report's
	## rejected count says how often the generator misses. `show` prints the
	## state and what one step from it found.
	##
	## `examples` are states to start the search from. The platform encodes
	## each one as a corpus seed and mutates the encoded state directly, which
	## gives the fuzzer valid states to vary even when the generator almost
	## never makes one.
	##
	## ```roc
	## target = Model.step_target({
	## 	name: "counter steps",
	## 	machine: counter,
	## 	generator: Fuzz.u64_in(0, 3),
	## 	examples: [Fuzz.example({ name: "at the top", revision: "1", make: || 3 })],
	## })
	## ```
	##
	## It is worth its cost when a bug lies further from `init` than a walk
	## goes, and it asks two things of you: `always` rules strong enough that
	## no unreachable state satisfies them (see [`step_from`](#Model.step_from)),
	## and a generator that makes states which satisfy them often.
	step_target : { name : Str, machine : Machine(state, event), generator : Fuzz.Generator(state), examples : List(Fuzz.Example(state)) } -> Target
		where [state.is_eq : state, state -> Bool, state.Fuzz.Encodable, state.Fuzz.Parseable(errs)]
	step_target = |{ name, machine, generator, examples }| Fuzz.target_with!({
		name,
		examples,
		generator,
		test!: |state| {
			report = step_report(machine, state)
			match report.verdict {
				Outside(_) => {
					fuzz_coverage!(Outside, report.outside_index)
					Fuzz.reject
				}
				Preserved(found) => {
					fuzz_coverage!(Step, report.steps)
					kept!(found.reached)
				}
				Broken(found) => {
					fuzz_coverage!(Step, report.steps)
					after_text = match report.after {
						Some(after) => Str.inspect(after)
						None => ""
					}
					Health.breadcrumb!(
						"step_target_failure",
						[
							{ key: "kind", value: "Broken" },
							{ key: "broken_rule", value: found.rule },
							{ key: "state", value: Str.inspect(state) },
							{ key: "event", value: Str.inspect(found.event) },
							{ key: "after", value: after_text },
						],
					)
					Telemetry.failed_check!("Broken: ${found.rule}")
					crash "${Str.inspect(report.verdict)} from ${Str.inspect(state)}"
				}
				Stuck(found) => {
					fuzz_coverage!(Step, report.steps)
					Health.breadcrumb!(
						"step_target_failure",
						[
							{ key: "kind", value: "Stuck" },
							{ key: "broken_rule", value: found.rule },
							{ key: "state", value: Str.inspect(state) },
							{ key: "event", value: "" },
							{ key: "after", value: "" },
						],
					)
					Telemetry.failed_check!("Stuck: ${found.rule}")
					crash "${Str.inspect(report.verdict)} from ${Str.inspect(state)}"
				}
			}
		},
		show: |state| Str.inspect({ state, step: step_from(machine, state) }),
	}).with_goals(goals(machine))

	# -- Spec quality: mutant oracle validation ------------------------------

	## A deliberately broken variant of a machine, used to test whether a
	## model's rules and search options actually detect the fault.
	Mutant(state, event) : {
		name : Str,
		machine : Machine(state, event),
	}

	## How a mutant was caught by the model's rules.
	Kill(event) : [
		Violated({ rule : Str, trace : List(event), blamed : List(Str) }),
		Deadlock({ rule : Str, trace : List(event), blamed : List(Str) }),
		Stranded({ rule : Str, trace : List(event), blamed : List(Str) }),
		Unfulfilled({ rule : Str, stem : List(event), cycle : List(event), blamed : List(Str) }),
		GoalUnreached({ rule : Str, extent : Extent }),
	]

	## Outcome for one mutant under [`check_mutants`](#Model.check_mutants).
	MutantResult(event) : {
		name : Str,
		outcome : [
			Killed(Kill(event)),
			Survived({ extent : Extent, states : U64, depth : U64 }),
			Inconclusive(Extent),
			Vacuous({ reason : Idle }),
			BoundedMiss({ rule : Str, extent : Extent }),
			KeyCollision({ trace : List(event) }),
			PorUnsound(IndependenceViolation(event)),
		],
		states : U64,
		steps : U64,
	}

	## Summary of testing a specification against a list of named mutants.
	## `all_killed` requires an exhausted, successful baseline, a nonempty
	## inventory and a kill for every mutant. A bounded or conditional
	## goal miss is inconclusive. A `Vacuous` mutant left the rules nothing to
	## test, so it is neither killed nor listed in `survived`.
	MutantReport(event) : {
		baseline : Report(event),
		baseline_ok : Bool,
		results : List(MutantResult(event)),
		killed : U64,
		survived : List(Str),
		all_killed : Bool,
	}

	## Verify that `baseline` holds and that every named mutant in `mutants`
	## fails under the same search `options`, recording the shortest
	## counterexample trace (and blamed rules) for each killed mutant.
	check_mutants : Machine(state, event), List(Mutant(state, event)), Options(state, event, key) -> MutantReport(event)
		where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
	check_mutants = |baseline, mutants, options| {
		validate_mutant_names(mutants)
		base_report = explore(baseline, options)
		baseline_ok = match base_report.verdict {
			Holds(Exhausted) => Bool.True
			_ => Bool.False
		}
		var $results = List.with_capacity(mutants.len())
		var $killed = 0.U64
		var $survived = []
		for mutant in mutants {
			report = explore(mutant.machine, options)
			outcome = match report.verdict {
				Holds(extent) if extent != Exhausted => Inconclusive(extent)
				Vacuous(details) => Vacuous(details)
				Holds(extent) => {
					$survived = $survived.append(mutant.name)
					Survived({ extent, states: report.states, depth: report.depth })
				}
				Violated({ rule, trace }) => {
					$killed = $killed + 1
					Killed(Violated({ rule, trace, blamed: report.blamed }))
				}
				Deadlock({ rule, trace }) => {
					$killed = $killed + 1
					Killed(Deadlock({ rule, trace, blamed: report.blamed }))
				}
				Stranded({ rule, trace }) => {
					$killed = $killed + 1
					Killed(Stranded({ rule, trace, blamed: report.blamed }))
				}
				Unfulfilled({ rule, stem, cycle }) => {
					$killed = $killed + 1
					Killed(Unfulfilled({ rule, stem, cycle, blamed: report.blamed }))
				}
				KeyCollision(details) => KeyCollision(details)
				Unreached(details) if details.extent != Exhausted => BoundedMiss(details)
				Unreached({ rule, extent }) => {
					$killed = $killed + 1
					Killed(GoalUnreached({ rule, extent }))
				}
				PorUnsound(violation) => PorUnsound(violation)
			}
			$results = $results.append({
				name: mutant.name,
				outcome,
				states: report.states,
				steps: report.steps,
			})
		}
		{
			baseline: base_report,
			baseline_ok,
			results: $results,
			killed: $killed,
			survived: $survived,
			all_killed: baseline_ok and !mutants.is_empty() and $killed == mutants.len(),
		}
	}

	## The shortest counterexample trace that killed the named mutant, if it
	## was killed by a safety, deadlock, reachability or liveness violation.
	mutant_trace : MutantReport(event), Str -> Try(List(event), [NotFound, Survived, GoalOnly, InvalidReduction, Inconclusive])
	mutant_trace = |report, name| match report.results.find_first(|entry| entry.name == name) {
		Err(_) => Err(NotFound)
		Ok(entry) => match entry.outcome {
			Survived(_) => Err(Survived)
			Killed(Violated({ trace, .. })) => Ok(trace)
			Killed(Deadlock({ trace, .. })) => Ok(trace)
			Killed(Stranded({ trace, .. })) => Ok(trace)
			Killed(Unfulfilled({ stem, cycle, .. })) => Ok(stem.concat(cycle))
			Killed(GoalUnreached(_)) => Err(GoalOnly)
			PorUnsound(_) | KeyCollision(_) => Err(InvalidReduction)
			Inconclusive(_) | BoundedMiss(_) | Vacuous(_) => Err(Inconclusive)
		}
	}

	## A mutant-check report in plain words.
	explain_mutants : MutantReport(event) -> Str
	explain_mutants = |report| {
		total = report.results.len().to_str()
		killed = report.killed.to_str()
		vacuous = report.results.keep_if(
			|result| match result.outcome {
				Vacuous(_) => Bool.True
				_ => Bool.False
			},
		).map(|result| result.name)
		untested = if vacuous.is_empty() {
			""
		} else {
			" Neither killed nor survived, because nothing happened that the rules could test: ${quoted(vacuous)}."
		}
		if !report.baseline_ok {
			"Baseline failed or was incomplete (${explain(report.baseline)})."
		} else if report.results.is_empty() {
			"No mutants supplied. Mutation validation is inconclusive."
		} else if report.all_killed {
			"All ${killed} of ${total} mutants killed. Baseline: ${explain(report.baseline)}"
		} else if !report.survived.is_empty() {
			"Spec quality failure: ${report.survived.len().to_str()} of ${total} mutants survived (${quoted(report.survived)}); ${killed} killed.${untested}"
		} else {
			"Mutation validation incomplete or reduction invalid, ${killed} of ${total} killed.${untested}"
		}
	}

	## Configuration for [`mutants_target`](#Model.mutants_target).
	MutantsTarget(state, event, key) := {
		name : Str,
		baseline : Machine(state, event),
		mutants : List(Mutant(state, event)),
		options : Options(state, event, key),
		show_state : state -> Str,
		show_event : event -> Str,
		state_fields : state -> List({ key : Str, value : Str }) ?? no_fields,
		events : List(event) ?? [],
		seconds_per_mutant : U64 ?? 5,
		paired_target_name : Str ?? "",
	}

	## Suite target checking a model's oracle against named mutated machines,
	## running the baseline first and each mutant in an isolated subtarget.
	mutants_target : MutantsTarget(state, event, key) -> Target
		where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
	mutants_target = |config| {
		validate_mutant_names(config.mutants)
		Target.new_mutants({
			name: config.name,
			kind: ModelMutants,
			baseline: || explore_target({
				name: "${config.name}::baseline",
				machine: config.baseline,
				options: config.options,
				show_state: config.show_state,
				show_event: config.show_event,
				state_fields: config.state_fields,
				events: config.events,
				paired_target_name: config.paired_target_name,
			}),
			mutants: config.mutants.map(
				|mutant| {
					name: mutant.name,
					target: || explore_target({
						name: "${config.name}::${mutant.name}",
						machine: mutant.machine,
						options: config.options,
						show_state: config.show_state,
						show_event: config.show_event,
						state_fields: config.state_fields,
						events: config.events,
						paired_target_name: config.paired_target_name,
					}),
				},
			),
			seconds_per_mutant: config.seconds_per_mutant,
			paired_target_name: config.paired_target_name,
		})
	}

	# -- Symbolic verification (`Solve`-backed proofs and BMC) ----------------

	## One guarded symbolic transition. Construct with [`symbolic_action`](#Model.symbolic_action)
	## for unit events or [`symbolic_action_with`](#Model.symbolic_action_with) for parameterized events.
	SymbolicAction(state, event) : SymbolicModel.Action(state, event)

	## Configuration for [`symbolic_action_with`](#Model.symbolic_action_with).
	SymbolicActionConfig(state, event) : SymbolicModel.ActionConfig(state, event)

	## Options for [`prove_inductive`](#Model.prove_inductive).
	InductiveOptions : SymbolicModel.InductiveOptions

	## Options for [`bmc`](#Model.bmc).
	BmcOptions : SymbolicModel.BmcOptions

	## Options for [`prove_k_inductive`](#Model.prove_k_inductive).
	KInductiveOptions : SymbolicModel.KInductiveOptions

	## Options for [`find_goal`](#Model.find_goal).
	GoalOptions : SymbolicModel.GoalOptions

	## Symbolic state machine sharing `Rule(state, event, Solve.Claim)` with
	## concrete `Model` machines. Declare each numeric and Boolean field once
	## in `vars` and in each action's event builder. Use fixed constructors,
	## records, tuples, or fixed-length lists to assemble the fields. Rules
	## need unique names. Proofs derive exact equality from these fields.
	## Cross-checks also test your `same`, `choose` and `share` helpers.
	##
	## With `check_goals: CheckWithin(d)`, compact safety APIs return
	## `Err(UnreachedGoal(..))` or `Err(GaveUp(..))` when goal checking fails.
	## Use the detailed APIs for separate safety and goal verdicts.
	SymbolicMachine(state, event) : {
		vars : Solve.Vars(state),
		init : state,
		same : state, state -> Solve.Claim,
		choose : Solve.Claim, state, state -> state,
		share : state -> state,
		actions : List(SymbolicAction(state, event)),
		rules : List(Rule(state, event, Solve.Claim)),
	}

	## Configuration for [`auto_symbolic_machine`](#Model.auto_symbolic_machine).
	AutoSymbolicMachine(state, event) : {
		vars : Solve.Vars(state),
		init : state,
		actions : List(SymbolicAction(state, event)),
		rules : List(Rule(state, event, Solve.Claim)),
	}

	## Build a [`SymbolicMachine`](#Model.SymbolicMachine) with `same`, `choose`,
	## and `share` derived structurally from `vars`, [`Solve.derive_choose`](#Solve.derive_choose),
	## and [`Solve.derive_share`](#Solve.derive_share).
	auto_symbolic_machine : AutoSymbolicMachine(state, event) -> SymbolicMachine(state, event)
		where [state.Solve.Symbolic, state.Solve.SymbolicDecode]
	auto_symbolic_machine = |cfg| {
		dom = Solve.domain(cfg.vars)
		{
			vars: cfg.vars,
			init: cfg.init,
			same: dom.equal,
			choose: |c, a, b| match Solve.derive_choose(c, a, b) {
				Ok(chosen) => chosen
				Err(ShapeMismatch(msg)) => crash "Model.auto_symbolic_machine: choose failed (${msg})"
			},
			share: |s| match Solve.derive_share(s) {
				Ok(shared) => shared
				Err(ShapeMismatch(msg)) => crash "Model.auto_symbolic_machine: share failed (${msg})"
			},
			actions: cfg.actions,
			rules: cfg.rules,
		}
	}

	## Compile primed transition assignments (`<field>' = <expr>`) over
	## fixed-shape record states and symbolic events. Rejects tag-union or
	## variable-length list states, missing `'`, duplicate assignments, unknown
	## state paths, and sort or width mismatches with `Err(InvalidRule(_))`.
	symbolic_step : Solve.Vars(s), Solve.Vars(e), Str -> Try((s, e -> s), [InvalidRule(Str)])
		where [s.Solve.Symbolic, s.Solve.SymbolicDecode, e.Solve.Symbolic]
	symbolic_step = |state_vars, event_vars, src| {
		state_schema = match Solve.schema_of(state_vars) {
			Ok(sc) => sc
			Err(err) => return Err(InvalidRule("state schema error: ${Str.inspect(err)}"))
		}
		if !SymbolicShape.is_fixed_shape(state_schema.tokens) {
			return Err(InvalidRule("Model.symbolic_step only supports fixed-shape record states; use Solve.derive_choose for tag unions or lists"))
		}
		event_schema = match Solve.schema_of(event_vars) {
			Ok(sc) => sc
			Err(err) => return Err(InvalidRule("event schema error: ${Str.inspect(err)}"))
		}
		var $env = Dict.empty()
		var $paths = []
		for path in state_schema.paths {
			match state_schema.fields.get(path) {
				Ok(info) => {
					$env = $env.insert(path, { leaf_slot: info.leaf_slot, sort: info.sort })
					$paths = $paths.append(path)
				}
				Err(_) => {}
			}
		}
		ev_offset = state_schema.leaf_count
		if event_schema.leaf_count == 1 and event_schema.paths.is_empty() {
			match SymbolicShape.single_leaf_sort(event_schema.tokens) {
				Ok(sort) => {
					$env = $env.insert("event", { leaf_slot: ev_offset, sort })
					$paths = $paths.append("event")
				}
				Err(_) => {}
			}
		}
		for epath in event_schema.paths {
			match event_schema.fields.get(epath) {
				Ok(einfo) => {
					qualified = "event.${epath}"
					entry = { leaf_slot: ev_offset + einfo.leaf_slot, sort: einfo.sort }
					$env = $env.insert(qualified, entry)
					$paths = $paths.append(qualified)
					if !$env.contains(epath) {
						$env = $env.insert(epath, entry)
						$paths = $paths.append(epath)
					}
				}
				Err(_) => {}
			}
		}
		available_state = if state_schema.paths.is_empty() {
			"(none)"
		} else {
			Str.join_with(state_schema.paths, ", ")
		}
		var $assigned = Set.empty()
		var $updates = []
		var $line_no = 0.U64
		for raw_line in src.split_on("\n") {
			$line_no = $line_no + 1
			line = trim_ascii(raw_line)
			if !line.is_empty() and !line.starts_with("#") {
				{ before, after } = match line.split_first("=") {
					Ok(parts) => parts
					Err(_) => return Err(InvalidRule("line ${$line_no.to_str()}: expected \"<path>' = <expr>\""))
				}
				lhs = trim_ascii(before)
				rhs = trim_ascii(after)
				if !lhs.ends_with("'") {
					return Err(InvalidRule("line ${$line_no.to_str()}: left-hand side '${lhs}' must end with '\''"))
				}
				lhs_bytes = lhs.to_utf8()
				target_path = trim_ascii(Str.from_utf8_lossy(lhs_bytes.drop_last(1)))
				target_info = match state_schema.fields.get(target_path) {
					Ok(info) => info
					Err(_) => return Err(InvalidRule("line ${$line_no.to_str()}: unknown state field '${target_path}' (available: ${available_state})"))
				}
				if $assigned.contains(target_path) {
					return Err(InvalidRule("line ${$line_no.to_str()}: duplicate assignment to '${target_path}'"))
				}
				$assigned = $assigned.insert(target_path)
				compiled_expr = match SolveDsl.compile_assign_with_schema(rhs, $env, $paths, target_info.sort) {
					Ok(ast) => ast
					Err(msg) => return Err(InvalidRule("line ${$line_no.to_str()} (${target_path}'): ${msg}"))
				}
				$updates = $updates.append({
					path: target_path,
					token_index: target_info.token_index,
					sort: target_info.sort,
					expr: compiled_expr,
				})
			}
		}
		updates = $updates
		Ok(
			|s, e| {
				s_toks = encode_sym(s)
				e_toks = encode_sym(e)
				s_leaves = match SymbolicShape.check_runtime_shape(state_schema.tokens, s_toks) {
					Ok(ls) => ls
					Err(msg) => crash "Model.symbolic_step: state shape mismatch (${msg})"
				}
				e_leaves = match SymbolicShape.check_runtime_shape(event_schema.tokens, e_toks) {
					Ok(ls) => ls
					Err(msg) => crash "Model.symbolic_step: event shape mismatch (${msg})"
				}
				leaves = s_leaves.concat(e_leaves)
				var $patched = s_toks
				for upd in updates {
					val_term = SolveDsl.eval_with_leaves(upd.expr, leaves)
					tok = match upd.sort {
						Word(_) => SymbolicShape.word(val_term)
						Bit => SymbolicShape.bit(val_term)
					}
					$patched = match $patched.set(upd.token_index, tok) {
						Ok(next) => next
						Err(_) => crash "Model.symbolic_step: token index out of bounds for '${upd.path}'"
					}
				}
				match SymbolicShape.decode_tokens($patched) {
					Ok(next_state) => next_state
					Err(ShapeMismatch(msg)) => crash "Model.symbolic_step: failed to decode updated state (${msg})"
				}
			},
		)
	}

	## Problem returned when a symbolic machine or `Solve` query is invalid or unsolvable.
	SymbolicProblem : SymbolicModel.Problem

	## Result of [`prove_inductive`](#Model.prove_inductive).
	InductionVerdict(state, event) : SymbolicModel.InductionVerdict(state, event)

	## Result of [`bmc`](#Model.bmc).
	BmcVerdict(state, event) : SymbolicModel.BmcVerdict(state, event)

	## Result of [`prove_k_inductive`](#Model.prove_k_inductive).
	KInductionVerdict(state, event) : SymbolicModel.KInductionVerdict(state, event)

	## Result of [`find_goal`](#Model.find_goal).
	GoalVerdict(state, event) : SymbolicModel.GoalVerdict(state, event)

	## Solver telemetry metric for one symbolic SAT claim.
	SymbolicClaimMetric : SymbolicModel.ClaimMetric

	## Action guard non-vacuity check result for one symbolic action.
	SymbolicActionVacuity(event) : SymbolicModel.ActionVacuity(event)

	## Result of checking one symbolic `sometimes` or `step_sometimes` goal.
	SymbolicGoalCheck(state, event) : SymbolicModel.GoalCheck(state, event)

	## Symbolic rules partitioned by kind.
	SortedRules(state, event, truth) : SymbolicModel.SortedRules(state, event, truth)

	## Partition a rule list into symbolic rule buckets and unsupported temporal rules.
	sort_rules : List(Rule(state, event, truth)) -> SortedRules(state, event, truth)
	sort_rules = |rules| {
		var $always = []
		var $goals = []
		var $rest = []
		var $step_always = []
		var $step_goals = []
		var $unsupported = []
		var $id = 0
		for rule in rules {
			match rule {
				Always(name, test) => {
					$always = $always.append({ id: $id, name, test: erased(test) })
				}
				Sometimes(name, test) => {
					$goals = $goals.append({ id: $id, name, test: erased(test) })
				}
				AtRest(name, test) => {
					$rest = $rest.append({ id: $id, name, test: erased(test) })
				}
				StepAlways(name, test) => {
					$step_always = $step_always.append({ id: $id, name, test: erased(test) })
				}
				StepSometimes(name, test) => {
					$step_goals = $step_goals.append({ id: $id, name, test: erased(test) })
				}
				AlwaysReachable(name, _) => {
					$unsupported = $unsupported.append({ name, kind: "always_reachable" })
				}
				Eventually(name, _) => {
					$unsupported = $unsupported.append({ name, kind: "eventually" })
				}
				LeadsTo(name, _, _) => {
					$unsupported = $unsupported.append({ name, kind: "leads_to" })
				}
				WeaklyFair(name, _) => {
					$unsupported = $unsupported.append({ name, kind: "weakly_fair" })
				}
				StronglyFair(name, _) => {
					$unsupported = $unsupported.append({ name, kind: "strongly_fair" })
				}
			}
			$id = $id + 1
		}
		{ always: $always, goals: $goals, rest: $rest, step_always: $step_always, step_goals: $step_goals, unsupported: $unsupported }
	}

	## Build a unit symbolic action with a constant tag `event`, `guard`, and `step`.
	symbolic_action : event, (state -> Solve.Claim), (state -> state) -> SymbolicAction(state, event)
	symbolic_action = SymbolicModel.action

	## Build a parameterized symbolic action with declared `event` variables,
	## `guard`, `step`, and optional `progress_witness` for `at_rest` checks.
	symbolic_action_with : SymbolicActionConfig(state, event) -> SymbolicAction(state, event)
	symbolic_action_with = SymbolicModel.action_with

	## Prove `always`, `step_always`, and `at_rest` rules by 1-step induction across
	## the full symbolic state space within a total conflict `budget`.
	prove_inductive : SymbolicMachine(state, event), InductiveOptions -> Try(InductionVerdict(state, event), SymbolicProblem)
		where [state.Solve.Symbolic, event.Solve.Symbolic]
	prove_inductive = |machine, cfg| SymbolicModel.prove_inductive(lower_machine(machine), cfg)

	## Like [`prove_inductive`](#Model.prove_inductive), also returning per-claim
	## certification metrics, action-guard vacuity results, and checked goals.
	prove_inductive_detailed : SymbolicMachine(state, event),
	InductiveOptions -> Try(
		{
			verdict : InductionVerdict(state, event),
			claims : List(SymbolicClaimMetric),
			action_vacuity : List(SymbolicActionVacuity(event)),
			goals : List(SymbolicGoalCheck(state, event)),
		},
		SymbolicProblem,
	)
		where [state.Solve.Symbolic, event.Solve.Symbolic]
	prove_inductive_detailed = |machine, cfg| {
		res = SymbolicModel.prove_inductive_with_metrics(lower_machine(machine), cfg)?
		Ok({ verdict: res.verdict, claims: res.claims, action_vacuity: res.action_vacuity, goals: res.goals })
	}

	## Bounded model checking from `init` up to `depth` symbolic steps within a total conflict `budget`.
	##
	## `Holds` carries `longest_run`, the length of the longest run the solver
	## found. When it is less than `depth`, the machine stopped before the
	## bound or the budget hid a longer run. The verdict is `Vacuous` when no
	## action can happen in `init`, and `VacuousAction` when no state that
	## satisfies the `always` rules enables an action; `vacuity: Ignore` skips
	## that second check.
	bmc : SymbolicMachine(state, event), BmcOptions -> Try(BmcVerdict(state, event), SymbolicProblem)
		where [state.Solve.Symbolic, event.Solve.Symbolic]
	bmc = |machine, cfg| SymbolicModel.bmc(lower_machine(machine), cfg)

	## Like [`bmc`](#Model.bmc), also returning per-claim certification metrics,
	## action-guard vacuity results, and checked goals.
	bmc_detailed : SymbolicMachine(state, event),
	BmcOptions -> Try(
		{
			verdict : BmcVerdict(state, event),
			claims : List(SymbolicClaimMetric),
			action_vacuity : List(SymbolicActionVacuity(event)),
			goals : List(SymbolicGoalCheck(state, event)),
		},
		SymbolicProblem,
	)
		where [state.Solve.Symbolic, event.Solve.Symbolic]
	bmc_detailed = |machine, cfg| SymbolicModel.bmc_with_metrics(lower_machine(machine), cfg)

	## Prove safety and `at_rest` by k-step simple-path induction for `k = 1..=max_k`.
	prove_k_inductive : SymbolicMachine(state, event), KInductiveOptions -> Try(KInductionVerdict(state, event), SymbolicProblem)
		where [state.Solve.Symbolic, event.Solve.Symbolic]
	prove_k_inductive = |machine, cfg| SymbolicModel.prove_k_inductive(lower_machine(machine), cfg)

	## Like [`prove_k_inductive`](#Model.prove_k_inductive), also returning per-claim
	## certification metrics, action-guard vacuity results, and checked goals.
	prove_k_inductive_detailed : SymbolicMachine(state, event),
	KInductiveOptions -> Try(
		{
			verdict : KInductionVerdict(state, event),
			claims : List(SymbolicClaimMetric),
			action_vacuity : List(SymbolicActionVacuity(event)),
			goals : List(SymbolicGoalCheck(state, event)),
		},
		SymbolicProblem,
	)
		where [state.Solve.Symbolic, event.Solve.Symbolic]
	prove_k_inductive_detailed = |machine, cfg| SymbolicModel.prove_k_inductive_with_metrics(lower_machine(machine), cfg)

	## Find a shortest concrete trace up to `depth` reaching the named `sometimes`
	## or `step_sometimes` goal.
	find_goal : SymbolicMachine(state, event), Str, GoalOptions -> Try(GoalVerdict(state, event), SymbolicProblem)
		where [state.Solve.Symbolic, event.Solve.Symbolic]
	find_goal = |machine, goal_name, cfg| SymbolicModel.find_goal(lower_machine(machine), goal_name, cfg)

	## Like [`find_goal`](#Model.find_goal), also returning per-claim certification metrics and effort.
	find_goal_detailed : SymbolicMachine(state, event),
	Str,
	GoalOptions -> Try(
		{
			verdict : GoalVerdict(state, event),
			claims : List(SymbolicClaimMetric),
			effort : Solve.Effort,
		},
		SymbolicProblem,
	)
		where [state.Solve.Symbolic, event.Solve.Symbolic]
	find_goal_detailed = |machine, goal_name, cfg| SymbolicModel.find_goal_with_metrics(lower_machine(machine), goal_name, cfg)

	## Configuration for [`prove_inductive_target`](#Model.prove_inductive_target).
	ProveInductiveTarget(state, event) := {
		name : Str,
		machine : SymbolicMachine(state, event),
		show_state : state -> Str,
		show_event : event -> Str,
		state_fields : state -> List({ key : Str, value : Str }) ?? no_fields,
		budget : U64 ?? Solve.default_budget,
		certify : Solve.Certify ?? Auto,
		vacuity : [Check, Ignore] ?? Check,
		check_goals : [Ignore, CheckWithin(U64)] ?? Ignore,
		paired_target_name : Str ?? "",
	}

	## Configuration for [`bmc_target`](#Model.bmc_target).
	BmcTarget(state, event) := {
		name : Str,
		machine : SymbolicMachine(state, event),
		depth : U64,
		show_state : state -> Str,
		show_event : event -> Str,
		state_fields : state -> List({ key : Str, value : Str }) ?? no_fields,
		budget : U64 ?? Solve.default_budget,
		certify : Solve.Certify ?? Auto,
		vacuity : [Check, Ignore] ?? Check,
		check_goals : [Ignore, CheckWithin(U64)] ?? Ignore,
		paired_target_name : Str ?? "",
	}

	## Configuration for [`prove_k_inductive_target`](#Model.prove_k_inductive_target).
	ProveKInductiveTarget(state, event) := {
		name : Str,
		machine : SymbolicMachine(state, event),
		max_k : U64,
		show_state : state -> Str,
		show_event : event -> Str,
		state_fields : state -> List({ key : Str, value : Str }) ?? no_fields,
		budget : U64 ?? Solve.default_budget,
		certify : Solve.Certify ?? Auto,
		vacuity : [Check, Ignore] ?? Check,
		check_goals : [Ignore, CheckWithin(U64)] ?? Ignore,
		paired_target_name : Str ?? "",
	}

	## Run symbolic 1-step induction as a suite verification target.
	prove_inductive_target : ProveInductiveTarget(state, event) -> Target
		where [state.Solve.Symbolic, event.Solve.Symbolic]
	prove_inductive_target = |config| Target.new_verification_with({
		name: config.name,
		kind: ModelExplore,
		run!: |flags| run_prove_inductive_target!(config, Target.verification_certify(flags)),
	}).with_paired_target(config.paired_target_name)

	## Run symbolic bounded model checking as a suite verification target.
	## Passing within `depth` exits with status `4` (`passed_bounded`).
	bmc_target : BmcTarget(state, event) -> Target
		where [state.Solve.Symbolic, event.Solve.Symbolic]
	bmc_target = |config| Target.new_verification_with({
		name: config.name,
		kind: ModelExplore,
		run!: |flags| run_bmc_target!(config, Target.verification_certify(flags)),
	}).with_paired_target(config.paired_target_name)

	## Run k-step simple-path induction as a suite verification target.
	prove_k_inductive_target : ProveKInductiveTarget(state, event) -> Target
		where [state.Solve.Symbolic, event.Solve.Symbolic]
	prove_k_inductive_target = |config| Target.new_verification_with({
		name: config.name,
		kind: ModelExplore,
		run!: |flags| run_prove_k_inductive_target!(config, Target.verification_certify(flags)),
	}).with_paired_target(config.paired_target_name)

	# -- Zero-SAT differential cross-checking (`Machine` <-> `SymbolicMachine`) --

	## Bridge lifting concrete states and events to ground symbolic terms for
	## zero-SAT differential cross-checking via `.eval()`.
	CrossCheckBridge(c_state, c_event, s_state, s_event) := {
		lift_state : c_state -> s_state,
		lift_event : c_event -> s_event,
		action_index : c_event -> U64,
		probe_events : c_state -> List(c_event) ?? no_probe_events,
		check_helpers : Bool ?? Bool.True,
		check_symbolic_only_rules : Bool ?? Bool.True,
		require_matching_rules : Bool ?? Bool.False,
	}

	## Build a zero-boilerplate `CrossCheckBridge` when concrete and symbolic
	## machines share unit event tags (`c_event == s_event`), extracting each
	## action's constant tag via `Solve.extract_pure` with zero SAT calls and
	## automatically probing all unit events at every visited state.
	unit_bridge : SymbolicMachine(s_state, event), (c_state -> s_state) -> CrossCheckBridge(c_state, event, s_state, event)
		where [event.is_eq : event, event -> Bool]
	unit_bridge = |symbolic, lift_state| {
		var $events = List.with_capacity(symbolic.actions.len())
		var $idx = 0
		for act in symbolic.actions {
			if !act.is_unit {
				crash "Model.unit_bridge: action ${$idx.to_str()} is not a unit action; build a CrossCheckBridge directly"
			}
			ev = match Solve.extract_pure(act.event) {
				Ok(u) => u
				Err(_) => crash "Model.unit_bridge: action ${$idx.to_str()} declares free variables; build a CrossCheckBridge directly"
			}
			$events = $events.append(ev)
			$idx = $idx + 1
		}
		events = $events
		{
			lift_state,
			lift_event: |ev| ev,
			action_index: |ev| position(events, ev) ?? events.len(),
			probe_events: |_| events,
		}
	}

	## One concrete-vs-symbolic discrepancy found during zero-SAT cross-checking.
	Discrepancy(c_state, c_event) : [
		InitMismatch({ concrete : c_state }),
		StateOutsideDomain({ state : c_state }),
		EventOutsideDomain({ state : c_state, event : c_event, index : U64 }),
		HelperMismatch({ helper : [Same, Share, Choose], state : c_state }),
		InvalidActionIndex({ state : c_state, event : c_event, index : U64, action_count : U64 }),
		GuardMismatch({ state : c_state, event : c_event, concrete_enabled : Bool, symbolic_enabled : Bool }),
		StepMismatch({ state : c_state, event : c_event, concrete_after : c_state }),
		AtRestMismatch({ state : c_state, concrete_at_rest : Bool, symbolic_at_rest : Bool }),
		RuleMismatch({ kind : Str, rule : Str, state : c_state, concrete : Bool, symbolic : Bool }),
		RuleInventoryMismatch({ side : [ConcreteOnly, SymbolicOnly], kind : Str, rule : Str }),
		SymbolicInvariantViolated({ rule : Str, state : c_state }),
		SymbolicCrashed({ context : Str, state : c_state, problem : SymbolicProblem }),
	]

	## Result of differential cross-checking between a concrete `Machine` and a `SymbolicMachine`.
	## `Probed` means concrete exploration finished but guard probes cannot
	## establish coverage of every symbolic action and payload, or the key
	## merged distinct concrete states.
	CrossCheckVerdict(c_state, c_event) : [
		Agreed({ states : U64, steps : U64, extent : [Trace, Exhausted, Bounded, Probed] }),
		Disagreed({ trace : List(c_event), discrepancy : Discrepancy(c_state, c_event) }),
		Disabled({ at : U64, trace : List(c_event) }),
	]

	## Options for [`cross_check_explore`](#Model.cross_check_explore).
	CrossCheckExploreConfig(c_state, c_event, s_state, s_event, key) := {
		concrete : Machine(c_state, c_event),
		symbolic : SymbolicMachine(s_state, s_event),
		bridge : CrossCheckBridge(c_state, c_event, s_state, s_event),
		depth : U64,
		key : c_state -> key,
		max_states : U64 ?? U64.highest,
	}

	## Configuration for [`cross_check_walk_target`](#Model.cross_check_walk_target).
	CrossCheckWalkTarget(c_state, c_event, s_state, s_event) := {
		name : Str,
		concrete : Machine(c_state, c_event),
		symbolic : SymbolicMachine(s_state, s_event),
		bridge : CrossCheckBridge(c_state, c_event, s_state, s_event),
		examples : List(Fuzz.Example(List(U8))) ?? [],
		paired_target_name : Str ?? "",
	}

	## Configuration for [`cross_check_apply_target`](#Model.cross_check_apply_target).
	CrossCheckApplyTarget(c_state, c_event, s_state, s_event) := {
		name : Str,
		concrete : Machine(c_state, c_event),
		symbolic : SymbolicMachine(s_state, s_event),
		bridge : CrossCheckBridge(c_state, c_event, s_state, s_event),
		decode : List(U8) -> List(c_event),
		examples : List(Fuzz.Example(List(U8))) ?? [],
		paired_target_name : Str ?? "",
	}

	## Differentially cross-check a concrete trace against a `SymbolicMachine`
	## purely via `.eval()` with zero SAT calls.
	cross_check_trace : {
		concrete : Machine(c_state, c_event),
		symbolic : SymbolicMachine(s_state, s_event),
		bridge : CrossCheckBridge(c_state, c_event, s_state, s_event),
		trace : List(c_event),
	} -> CrossCheckVerdict(c_state, c_event)
		where [s_state.Solve.Symbolic, s_event.Solve.Symbolic, c_state.is_eq : c_state, c_state -> Bool, c_event.is_eq : c_event, c_event -> Bool]
	cross_check_trace = |{ concrete, symbolic, bridge, trace }|
		run_cross_check_trace(concrete, symbolic, bridge, trace)

	## Breadth-first explore `concrete` up to `depth` and cross-check every
	## visited state and transition against `symbolic` with zero SAT calls,
	## returning a shortest discrepancy trace if the two models diverge.
	cross_check_explore : CrossCheckExploreConfig(c_state, c_event, s_state, s_event, key) -> CrossCheckVerdict(c_state, c_event)
		where [s_state.Solve.Symbolic, s_event.Solve.Symbolic, c_state.is_eq : c_state, c_state -> Bool, c_event.is_eq : c_event, c_event -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
	cross_check_explore = |config|
		run_cross_check_explore(config)

	## Replay a symbolic counterexample or witness trace (from `bmc`,
	## `prove_k_inductive`, or `find_goal`) on the concrete `Machine` by lowering
	## each symbolic event and running [`cross_check_trace`](#Model.cross_check_trace).
	replay_symbolic_trace : {
		concrete : Machine(c_state, c_event),
		symbolic : SymbolicMachine(s_state, s_event),
		bridge : CrossCheckBridge(c_state, c_event, s_state, s_event),
		lower_event : s_event -> c_event,
		trace : List(s_event),
	} -> CrossCheckVerdict(c_state, c_event)
		where [s_state.Solve.Symbolic, s_event.Solve.Symbolic, c_state.is_eq : c_state, c_state -> Bool, c_event.is_eq : c_event, c_event -> Bool]
	replay_symbolic_trace = |{ concrete, symbolic, bridge, lower_event, trace }|
		run_cross_check_trace(concrete, symbolic, bridge, trace.map(lower_event))

	## Fuzz target driving random walks on `concrete` and differentially
	## checking every step against `symbolic` with zero SAT calls.
	cross_check_walk_target : CrossCheckWalkTarget(c_state, c_event, s_state, s_event) -> Target
		where [s_state.Solve.Symbolic, s_event.Solve.Symbolic, c_state.is_eq : c_state, c_state -> Bool, c_event.is_eq : c_event, c_event -> Bool]
	cross_check_walk_target = |config| {
		concrete = config.concrete
		symbolic = config.symbolic
		bridge = config.bridge
		Fuzz.target_with!({
			name: config.name,
			examples: config.examples,
			generator: Fuzz.raw_bytes,
			test!: |bytes| {
				ran = run_cross_check_walk(concrete, symbolic, bridge, bytes)
				note_walk_choices!(ran.widest)
				match ran.verdict {
					Agreed(_) => {
						Star.mark!("symbolic and concrete agreed")
						Fuzz.keep
					}
					Disagreed({ trace, discrepancy }) => {
						Telemetry.failed_check!(discrepancy_name(discrepancy))
						crash "Model.cross_check_walk_target: ${Str.inspect(discrepancy)} after ${Str.inspect(trace)}"
					}
					Disabled({ at, trace }) => {
						Telemetry.failed_check!("disabled event")
						crash "Model.cross_check_walk_target: disabled event at ${at.to_str()} after ${Str.inspect(trace)}"
					}
				}
			},
			show: |bytes| Str.inspect(run_cross_check_walk(concrete, symbolic, bridge, bytes).verdict),
			paired_target_name: config.paired_target_name,
		}).with_goals(["symbolic and concrete agreed"])
	}

	## Fuzz target decoding arbitrary concrete event sequences and differentially
	## checking guards, transitions, helpers, and rules against `symbolic` with
	## zero SAT calls.
	cross_check_apply_target : CrossCheckApplyTarget(c_state, c_event, s_state, s_event) -> Target
		where [s_state.Solve.Symbolic, s_event.Solve.Symbolic, c_state.is_eq : c_state, c_state -> Bool, c_event.is_eq : c_event, c_event -> Bool]
	cross_check_apply_target = |config| {
		concrete = config.concrete
		symbolic = config.symbolic
		bridge = config.bridge
		decode = config.decode
		Fuzz.target_with!({
			name: config.name,
			examples: config.examples,
			generator: Fuzz.raw_bytes,
			test!: |bytes| match run_cross_check_applied(concrete, symbolic, bridge, decode(bytes)) {
				Agreed(_) => {
					Star.mark!("symbolic and concrete agreed")
					Fuzz.keep
				}
				Disagreed({ trace, discrepancy }) => {
					Telemetry.failed_check!(discrepancy_name(discrepancy))
					crash "Model.cross_check_apply_target: ${Str.inspect(discrepancy)} after ${Str.inspect(trace)}"
				}
				Disabled({ at, trace }) => {
					Telemetry.failed_check!("disabled event")
					crash "Model.cross_check_apply_target: disabled event at ${at.to_str()} after ${Str.inspect(trace)}"
				}
			},
			show: |bytes| Str.inspect(decode(bytes)),
			paired_target_name: config.paired_target_name,
		}).with_goals(["symbolic and concrete agreed"])
	}
}

DedupId(key) : [ExactId(key), FpId((U64, U64))]

Seen(state, key) : [
	CheckedSeen(Dict(key, state)),
	CheckedFpSeen(Dict((U64, U64), state)),
	ExactSeen(Set(key)),
	FpSeen(Set((U64, U64))),
]

Index(key) : [ExactIndex(Dict(key, U64)), FpIndex(Dict((U64, U64), U64))]

SleepEntry(event) : { id : U64, sleep : List(event), expanded : Bool }

PorStatus(event) : [
	Disabled,
	Active((event, event -> Bool)),
	AutoDisabled(List(Str)),
]

KeyKind : [ExactKey, CustomKey]

SpotCheckMode : [SpotCheck, SkipSpotCheck]

SteppedPeer(state, event) : { event : event, after : state }

SpotCheckResult(event) : [
	SpotOk(U64),
	SpotUnsound(Model.IndependenceViolation(event)),
]

effective_verify : Model.Options(state, event, key) -> [NewStates, EveryStep]
effective_verify = |options| if (options.verify == EveryStep or is_fingerprint128(options.dedup) or options.key_mode == AssumeSymmetry) EveryStep else NewStates

independence_failure_name : Model.IndependenceFailureKind -> Str
independence_failure_name = |kind| match kind {
	Reflexive => "Reflexive"
	Asymmetric => "Asymmetric"
	DisablesPeer => "DisablesPeer"
	NonCommuting => "NonCommuting"
	KeyCollision => "KeyCollision"
}

check_transition_independence : {
	machine : Model.Machine(state, event),
	key : state -> key,
	independent : event, event -> Bool,
	trace : List(event),
	peers : List(SteppedPeer(state, event)),
	event : event,
	after : state,
} -> SpotCheckResult(event)
	where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, event.is_eq : event, event -> Bool]
check_transition_independence = |{ machine, key, independent, trace, peers, event, after }| {
	if independent(event, event) {
		return SpotUnsound({ kind: Reflexive, trace, first: event, second: event })
	}
	var $after_enabled = Unchecked
	for peer in peers {
		ab = independent(peer.event, event)
		ba = independent(event, peer.event)
		if ab != ba {
			return SpotUnsound({ kind: Asymmetric, trace, first: peer.event, second: event })
		}
		if ab {
			peer_enabled = (machine.enabled)(peer.after)
			if !list_contains(peer_enabled, event) {
				return SpotUnsound({ kind: DisablesPeer, trace, first: peer.event, second: event })
			}
			after_enabled = match $after_enabled {
				Checked(ev_list) => ev_list
				Unchecked => {
					computed = (machine.enabled)(after)
					$after_enabled = Checked(computed)
					computed
				}
			}
			if !list_contains(after_enabled, peer.event) {
				return SpotUnsound({ kind: DisablesPeer, trace, first: event, second: peer.event })
			}
			ab_state = (machine.step)(peer.after, event)
			ba_state = (machine.step)(after, peer.event)
			if ab_state != ba_state or key(ab_state) != key(ba_state) {
				return SpotUnsound({ kind: NonCommuting, trace, first: peer.event, second: event })
			}
		}
	}
	SpotOk(peers.len())
}

make_por_unsound_advance : {
	batch : BatchAcc(state, event, key),
	violation : Model.IndependenceViolation(event),
	rule_count : U64,
} -> Advance(state, event, key)
make_por_unsound_advance = |{ batch, violation, rule_count }| {
	activity: batch.activity,
	revisited: batch.revisited,
	self_loops: batch.self_loops,
	deadlocks: batch.deadlocks,
	next_count: batch.next.len(),
	result: Done({
		verdict: PorUnsound(violation),
		states: dedup_len(batch.seen),
		depth: batch.deepest,
		steps: batch.steps,
		blamed: [],
		reached: witnesses(batch.found, rule_count),
		unreached: waiting(batch.state_goals, batch.step_goals),
		bounded_reason: None,
		resting: batch.resting,
		untriggered: [],
	}),
}

spot_check_transition : {
	batch : BatchAcc(state, event, key),
	nacc : NodeAcc(state, event),
	machine : Model.Machine(state, event),
	key : state -> key,
	independent : event, event -> Bool,
	trace : List(event),
	event : event,
	after : state,
	rule_count : U64,
} -> [ContinueSpot(NodeAcc(state, event)), DoneSpot(Advance(state, event, key))]
	where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, event.is_eq : event, event -> Bool]
spot_check_transition = |{ batch, nacc, machine, key, independent, trace, event, after, rule_count }| match nacc.spot_check {
	SkipSpotCheck => ContinueSpot(nacc)
	SpotCheck => match check_transition_independence({
		machine,
		key,
		independent,
		trace,
		peers: nacc.stepped_peers,
		event,
		after,
	}) {
		SpotUnsound(violation) => DoneSpot(make_por_unsound_advance({ batch, violation, rule_count }))
		SpotOk(_) => ContinueSpot({ ..nacc, stepped_peers: nacc.stepped_peers.append({ event, after }) })
	}
}

SearchState(state, event, key) : {
	rules : Sorted(state, event),
	index : Index(key),
	graph : List(Visited(event)),
	liveness : List(LivenessNode(event)),
	found : List({ id : U64, rule : Str, trace : List(event) }),
	state_goals : List(Held(state)),
	step_goals : List(Held(Model.Transition(state, event))),
	seen : Seen(state, key),
	conditional : Bool,
	sleep_info : Dict(key, SleepEntry(event)),
	frontier : List(SearchNode(state, event, key)),
	level : U64,
	deepest : U64,
	steps : U64,
	budget_stopped : Bool,
	resting : [NoneSeen, After(List(event))],
}

SearchNode(state, event, key) : { state : state, id_key : DedupId(key), trace : List(event), id : U64, sleep : List(event) }

explore_with : Model.Machine(state, event), Model.Options(state, event, key), KeyKind -> Model.Report(event)
	where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
explore_with = |machine, options, key_kind| {
	var $search = match seed_search(machine, options, key_kind) {
		Ok(search) => search
		Err(report) => return report
	}
	while $search.level < options.depth and !$search.frontier.is_empty() and !$search.budget_stopped and dedup_len($search.seen) < options.max_states {
		advanced = advance_search(machine, options, $search, empty_activity(options.dedup), Bool.False, |_| "", |_| "")
		match advanced.result {
			More(next) => {
				$search = next
			}
			Done(report) => return report
		}
	}
	(report, _) = finish_search(machine, options, $search, empty_activity(options.dedup))
	report
}

seed_search : Model.Machine(state, event), Model.Options(state, event, key), KeyKind -> Try(SearchState(state, event, key), Model.Report(event))
	where [state.is_eq : state, state -> Bool, event.is_eq : event, event -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
seed_search = |machine, options, key_kind| {
	rules = sorted(machine.rules)
	init = machine.init
	match first_broken(rules.always, init) {
		Broken(rule) => {
			blamed = match options.blame {
				FirstRule => [rule]
				EveryRule => every_broken(rules.always, init)
			}
			return Err({
				verdict: Violated({ rule, trace: [] }),
				states: 1,
				depth: 0,
				steps: 0,
				blamed,
				reached: [],
				unreached: waiting(rules.goals, rules.step_goals),
				bounded_reason: None,
				resting: NoneSeen,
				untriggered: untriggered(rules.liveness, [make_liveness_node([], rules.liveness, init)]),
			})
		}
		Fine => {}
	}

	(init_id, exact_init) = make_dedup_id(options.key, options.dedup, init)
	track_reachable = !rules.reachable.is_empty()
	track_liveness = !rules.liveness.is_empty()
	tracking = track_reachable or track_liveness
	index = empty_index(options.dedup)
	seeded_index = if tracking {
		index_insert(index, init_id, 0)
	} else {
		index
	}
	graph = if track_reachable {
		[{ trace: [], next: [], stepped: Bool.False, meets: rules.reachable.map(|wanted| (wanted.test)(init)) }]
	} else {
		[]
	}
	liveness = if track_liveness {
		[make_liveness_node([], rules.liveness, init)]
	} else {
		[]
	}
	por_active = match resolve_por(options, rules) {
		Active(_) => Bool.True
		_ => Bool.False
	}
	# Graph and resting-state checks cannot use a quotient that forgets
	# labels or progress. Validate complete state equality on every revisit.
	check_identity = tracking or !rules.rest.is_empty() or por_active or (options.key_mode == CheckIdentity and !is_fingerprint128(options.dedup))
	preflight_ok = match (options.independent, por_active) {
		(ValidateIndependent(independent), Bool.True) => match Model.check_independence(machine, { depth: options.depth, max_states: options.max_states, key: options.key, independent }) {
			Unsound(e) => return Err({ verdict: PorUnsound(e), states: 1, depth: 0, steps: 0, blamed: [], reached: [], unreached: waiting(rules.goals, rules.step_goals), bounded_reason: None, resting: NoneSeen, untriggered: [] })
			Valid({ extent, .. }) => extent == Exhausted
		}
		_ => !por_active
	}
	sleep_info = match (por_active, exact_init) {
		(Bool.True, Ok(k)) => Dict.empty().insert(k, { id: 0, sleep: [], expanded: Bool.False })
		_ => Dict.empty()
	}
	found = rules.goals.keep_if(|wanted| (wanted.test)(init)).map(|met| { id: met.id, rule: met.name, trace: [] })
	state_goals = rules.goals.drop_if(|wanted| (wanted.test)(init))
	Ok({
		rules,
		index: seeded_index,
		graph,
		liveness,
		found,
		state_goals,
		step_goals: rules.step_goals,
		seen: dedup_insert(empty_seen(options.dedup, check_identity and key_kind == CustomKey), init_id, init),
		conditional: !check_identity or !preflight_ok,
		sleep_info,
		frontier: [{ state: init, id_key: init_id, trace: [], id: 0, sleep: [] }],
		level: 0,
		deepest: 0,
		steps: 0,
		budget_stopped: Bool.False,
		resting: NoneSeen,
	})
}

Advance(state, event, key) : {
	activity : Activity(key),
	revisited : U64,
	self_loops : U64,
	deadlocks : U64,
	next_count : U64,
	result : [More(SearchState(state, event, key)), Done(Model.Report(event))],
}

BatchAcc(state, event, key) : {
	activity : Activity(key),
	revisited : U64,
	self_loops : U64,
	deadlocks : U64,
	index : Index(key),
	graph : List(Visited(event)),
	liveness : List(LivenessNode(event)),
	found : List({ id : U64, rule : Str, trace : List(event) }),
	state_goals : List(Held(state)),
	step_goals : List(Held(Model.Transition(state, event))),
	seen : Seen(state, key),
	conditional : Bool,
	sleep_info : Dict(key, SleepEntry(event)),
	deepest : U64,
	steps : U64,
	budget_stopped : Bool,
	resting : [NoneSeen, After(List(event))],
	next : List(SearchNode(state, event, key)),
}

NodeAcc(state, event) : {
	moved : Bool,
	out : List(U64),
	liveness_out : List(LivenessEdge(event)),
	wf_enabled : List(U64),
	sf_enabled : List(U64),
	cur_sleep : List(event),
	slept_events : List(event),
	spot_check : SpotCheckMode,
	stepped_peers : List(SteppedPeer(state, event)),
}

init_batch_acc : SearchState(state, event, key), Activity(key) -> BatchAcc(state, event, key)
init_batch_acc = |search, activity| {
	activity,
	revisited: 0,
	self_loops: 0,
	deadlocks: 0,
	index: search.index,
	graph: search.graph,
	liveness: search.liveness,
	found: search.found,
	state_goals: search.state_goals,
	step_goals: search.step_goals,
	seen: search.seen,
	conditional: search.conditional,
	sleep_info: search.sleep_info,
	deepest: search.deepest,
	steps: search.steps,
	budget_stopped: search.budget_stopped,
	resting: search.resting,
	next: [],
}

prepare_node : BatchAcc(state, event, key), SearchNode(state, event, key), Bool, Bool, U64, U64 -> { batch : BatchAcc(state, event, key), nacc : NodeAcc(state, event) }
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
prepare_node = |batch, node, collect, por_active, wf_words, sf_words| {
	(node_sleep, next_sleep_info) = if por_active {
		match node.id_key {
			ExactId(k) => {
				s = match batch.sleep_info.get(k) {
					Ok(info) => info.sleep
					Err(_) => node.sleep
				}
				(s, batch.sleep_info.insert(k, { id: node.id, sleep: s, expanded: Bool.True }))
			}
			FpId(_) => (node.sleep, batch.sleep_info)
		}
	} else {
		([], batch.sleep_info)
	}
	next_activity = if collect {
		{ ..batch.activity, expanded: batch.activity.expanded + 1 }
	} else {
		batch.activity
	}
	spot_check = if (por_active) SpotCheck else SkipSpotCheck
	{
		batch: { ..batch, activity: next_activity, sleep_info: next_sleep_info },
		nacc: {
			moved: Bool.False,
			out: [],
			liveness_out: [],
			wf_enabled: bs_empty(wf_words),
			sf_enabled: bs_empty(sf_words),
			cur_sleep: node_sleep,
			slept_events: [],
			spot_check,
			stepped_peers: [],
		},
	}
}

record_enabled_activity : BatchAcc(state, event, key), List(event), (event -> Str) -> BatchAcc(state, event, key)
record_enabled_activity = |batch, enabled, show_event| {
	# A display name identifies an event in the matrix. Count it once
	# per source state even when several parameterized events share it.
	var $activity = batch.activity
	var $names = Set.empty()
	for event in enabled {
		name = show_event(event)
		if !$names.contains(name) {
			$activity = record_enabled($activity, name)
			$names = $names.insert(name)
		}
	}
	{ ..batch, activity: $activity }
}

process_transition : BatchAcc(state, event, key), NodeAcc(state, event), Model.Options(state, event, key), Sorted(state, event), SearchNode(state, event, key), event, state, U64, Bool, (state -> Str), (event -> Str), U64, Bool, Bool, Bool, Bool, (event, event -> Bool) -> [Continue({ batch : BatchAcc(state, event, key), nacc : NodeAcc(state, event) }), DoneAdvance(Advance(state, event, key))]
	where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
process_transition = |batch, nacc, options, rules, node, event, after, count, collect, show_state, show_event, search_level, every, track_reachable, track_liveness, por_active, indep_fn| {
	next_steps = batch.steps + 1
	(after_id, exact_after) = make_dedup_id(options.key, options.dedup, after)
	next_moved = nacc.moved or !dedup_id_eq(after_id, node.id_key)
	new = !dedup_contains(batch.seen, after_id)
	(next_activity, next_revisited, next_self_loops) = if collect {
		sl = if dedup_id_eq(after_id, node.id_key) {
			batch.self_loops + 1
		} else {
			batch.self_loops
		}
		rev = if !dedup_id_eq(after_id, node.id_key) and !new {
			batch.revisited + 1
		} else {
			batch.revisited
		}
		act = record_transition(batch.activity, node, after, after_id, new, dedup_len(batch.seen), show_state, show_event(event), search_level + 1)
		(act, rev, sl)
	} else {
		(batch.activity, batch.revisited, batch.self_loops)
	}
	look = new or every
	step = { before: node.state, event, after }
	state_broken = if (look) first_broken(rules.always, after) else Fine
	either_broken = match state_broken {
		Fine => first_broken(rules.step_always, step)
		Broken(rule) => Broken(rule)
	}
	match either_broken {
		Broken(rule) => {
			blamed = match options.blame {
				FirstRule => [rule]
				EveryRule => every_broken(rules.always, after).concat(every_broken(rules.step_always, step))
			}
			return DoneAdvance({
				activity: next_activity,
				revisited: next_revisited,
				self_loops: next_self_loops,
				deadlocks: batch.deadlocks,
				next_count: batch.next.len() + (
					if new {
						1
					} else {
						0
					}
				),
				result: Done({
					verdict: Violated({ rule, trace: node.trace.append(event) }),
					states: if (new) dedup_len(batch.seen) + 1 else dedup_len(batch.seen),
					depth: search_level + 1,
					steps: next_steps,
					blamed,
					reached: witnesses(batch.found, count),
					unreached: waiting(batch.state_goals, batch.step_goals),
					bounded_reason: None,
					resting: batch.resting,
					untriggered: untriggered(rules.liveness, batch.liveness),
				}),
			})
		}
		Fine => {}
	}
	if !new and key_collision(batch.seen, after_id, after) {
		return DoneAdvance({
			activity: next_activity,
			revisited: next_revisited,
			self_loops: next_self_loops,
			deadlocks: batch.deadlocks,
			next_count: batch.next.len(),
			result: Done({
				verdict: KeyCollision({ trace: node.trace.append(event) }),
				states: dedup_len(batch.seen),
				depth: search_level + 1,
				steps: next_steps,
				blamed: [],
				reached: witnesses(batch.found, count),
				unreached: waiting(batch.state_goals, batch.step_goals),
				bounded_reason: None,
				resting: batch.resting,
				untriggered: untriggered(rules.liveness, batch.liveness),
			}),
		})
	}
	state_hits = if look {
		(
			if collect {
				rules.goals
			} else {
				batch.state_goals
			}
		).keep_if(|wanted| (wanted.test)(after))
	} else {
		[]
	}
	step_hits = (
		if collect {
			rules.step_goals
		} else {
			batch.step_goals
		}
	).keep_if(|wanted| (wanted.test)(step))
	final_activity = if collect {
		hits = state_hits.map(|met| (met.id, met.name)).concat(step_hits.map(|met| (met.id, met.name)))
		record_goal_hits(next_activity, show_event(event), hits)
	} else {
		next_activity
	}
	var $found = batch.found
	var $state_goals = batch.state_goals
	var $step_goals = batch.step_goals
	if !state_hits.is_empty() {
		hit_ids = state_hits.map(|met| met.id)
		trace = node.trace.append(event)
		$found = $found.concat($state_goals.keep_if(|met| hit_ids.contains(met.id)).map(|met| { id: met.id, rule: met.name, trace }))
		$state_goals = $state_goals.drop_if(|met| hit_ids.contains(met.id))
	}
	if !step_hits.is_empty() {
		hit_ids = step_hits.map(|met| met.id)
		trace = node.trace.append(event)
		$found = $found.concat($step_goals.keep_if(|met| hit_ids.contains(met.id)).map(|met| { id: met.id, rule: met.name, trace }))
		$step_goals = $step_goals.drop_if(|met| hit_ids.contains(met.id))
	}
	var $index = batch.index
	var $graph = batch.graph
	var $liveness = batch.liveness
	var $out = nacc.out
	var $liveness_out = nacc.liveness_out
	var $wf_enabled = nacc.wf_enabled
	var $sf_enabled = nacc.sf_enabled
	if track_reachable or track_liveness {
		to_id = if new {
			next_id = dedup_len(batch.seen)
			$index = index_insert($index, after_id, next_id)
			if track_reachable {
				$graph = $graph.append({ trace: node.trace.append(event), next: [], stepped: Bool.False, meets: rules.reachable.map(|wanted| (wanted.test)(after)) })
			}
			if track_liveness {
				$liveness = $liveness.append(make_liveness_node(node.trace.append(event), rules.liveness, after))
			}
			next_id
		} else {
			match index_get($index, after_id) {
				Ok(existing) => existing
				Err(_) => 0
			}
		}
		if track_reachable {
			$out = $out.append(to_id)
		}
		if track_liveness {
			edge_wf = bs_from_tests(rules.weakly_fair, event)
			edge_sf = bs_from_tests(rules.strongly_fair, event)
			$wf_enabled = bs_or($wf_enabled, edge_wf)
			$sf_enabled = bs_or($sf_enabled, edge_sf)
			$liveness_out = $liveness_out.append({ event, to: to_id, wf_taken: edge_wf, sf_taken: edge_sf })
		}
	}
	var $seen = batch.seen
	var $sleep_info = batch.sleep_info
	var $next = batch.next
	var $deepest = batch.deepest
	var $cur_sleep = nacc.cur_sleep
	if por_active {
		child_sleep = $cur_sleep.keep_if(|slept| indep_fn(slept, event))
		$cur_sleep = $cur_sleep.append(event)
		match exact_after {
			Ok(ak) => {
				if new {
					id = dedup_len($seen)
					$seen = dedup_insert($seen, after_id, after)
					$sleep_info = $sleep_info.insert(ak, { id, sleep: child_sleep, expanded: Bool.False })
					$next = $next.append({ state: after, id_key: after_id, id, trace: node.trace.append(event), sleep: child_sleep })
					$deepest = search_level + 1
				} else {
					match $sleep_info.get(ak) {
						Ok(info) => {
							inter = info.sleep.keep_if(|e| list_contains(child_sleep, e))
							if inter.len() < info.sleep.len() {
								$sleep_info = $sleep_info.insert(ak, { id: info.id, sleep: inter, expanded: Bool.False })
								if info.expanded {
									$next = $next.append({ state: after, id_key: after_id, id: info.id, trace: node.trace.append(event), sleep: inter })
								}
							}
						}
						Err(_) => {}
					}
				}
			}
			Err(_) => {}
		}
	} else if new {
		id = dedup_len($seen)
		$seen = dedup_insert($seen, after_id, after)
		$next = $next.append({ state: after, id_key: after_id, id, trace: node.trace.append(event), sleep: [] })
		$deepest = search_level + 1
	}
	Continue({
		batch: {
			activity: final_activity,
			revisited: next_revisited,
			self_loops: next_self_loops,
			deadlocks: batch.deadlocks,
			index: $index,
			graph: $graph,
			liveness: $liveness,
			found: $found,
			state_goals: $state_goals,
			step_goals: $step_goals,
			seen: $seen,
			conditional: batch.conditional,
			sleep_info: $sleep_info,
			deepest: $deepest,
			steps: next_steps,
			budget_stopped: batch.budget_stopped,
			resting: batch.resting,
			next: $next,
		},
		nacc: {
			moved: next_moved,
			out: $out,
			liveness_out: $liveness_out,
			wf_enabled: $wf_enabled,
			sf_enabled: $sf_enabled,
			cur_sleep: $cur_sleep,
			slept_events: nacc.slept_events,
			spot_check: nacc.spot_check,
			stepped_peers: nacc.stepped_peers,
		},
	})
}

finalize_node : BatchAcc(state, event, key), NodeAcc(state, event), SearchNode(state, event, key), Bool, Bool, Bool, Bool -> BatchAcc(state, event, key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
finalize_node = |batch, nacc, node, tracking, track_reachable, track_liveness, collect| {
	var $graph = batch.graph
	var $liveness = batch.liveness
	if tracking {
		at = match index_get(batch.index, node.id_key) {
			Ok(existing) => existing
			Err(_) => 0
		}
		if track_reachable {
			match $graph.get(at) {
				Ok(stepped_from) => {
					$graph = $graph.set(at, { ..stepped_from, next: nacc.out, stepped: Bool.True }) ?? $graph
				}
				Err(_) => {}
			}
		}
		if track_liveness {
			match $liveness.get(at) {
				Ok(stepped_from) => {
					$liveness = $liveness.set(at, { ..stepped_from, edges: nacc.liveness_out, stepped: Bool.True, wf_enabled: nacc.wf_enabled, sf_enabled: nacc.sf_enabled }) ?? $liveness
				}
				Err(_) => {}
			}
		}
	}
	next_activity = if collect and !nacc.moved and batch.activity.small {
		{ ..batch.activity, resting: batch.activity.resting.insert(node.id) }
	} else {
		batch.activity
	}
	{ ..batch, graph: $graph, liveness: $liveness, activity: next_activity }
}

check_node_rest : BatchAcc(state, event, key), Bool, Sorted(state, event), Model.Options(state, event, key), SearchNode(state, event, key), U64 -> [ContinueRest(BatchAcc(state, event, key)), DoneRest(Advance(state, event, key))]
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
check_node_rest = |batch, moved, rules, options, node, count| {
	if !rules.rest.is_empty() and !moved {
		match first_broken(rules.rest, node.state) {
			Broken(rule) => {
				next_deadlocks = batch.deadlocks + 1
				blamed = match options.blame {
					FirstRule => [rule]
					EveryRule => every_broken(rules.rest, node.state)
				}
				DoneRest({
					activity: batch.activity,
					revisited: batch.revisited,
					self_loops: batch.self_loops,
					deadlocks: next_deadlocks,
					next_count: batch.next.len(),
					result: Done({
						verdict: Deadlock({ rule, trace: node.trace }),
						states: dedup_len(batch.seen),
						depth: batch.deepest,
						steps: batch.steps,
						blamed,
						reached: witnesses(batch.found, count),
						unreached: waiting(batch.state_goals, batch.step_goals),
						bounded_reason: None,
						resting: batch.resting,
						untriggered: untriggered(rules.liveness, batch.liveness),
					}),
				})
			}
			Fine => ContinueRest(batch)
		}
	} else {
		ContinueRest(batch)
	}
}

# A bounded search still owes at_rest on every state it has reached.
# Inspect enabled successors for movement only, without enqueuing edges.
check_boundary : Model.Machine(state, event), Model.Options(state, event, key), Sorted(state, event), List(SearchNode(state, event, key)), BatchAcc(state, event, key) -> [ContinueRest(BatchAcc(state, event, key)), DoneRest(Advance(state, event, key))]
	where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
check_boundary = |machine, options, rules, nodes, batch| {
	var $current = batch
	for node in nodes {
		if resting(machine, node.state) {
			if $current.activity.small and !$current.activity.states.is_empty() {
				activity = $current.activity
				$current = { ..$current, activity: { ..activity, resting: activity.resting.insert(node.id) } }
			}
			match check_node_rest($current, Bool.False, rules, options, node, machine.rules.len()) {
				DoneRest(done) => return DoneRest(done)
				ContinueRest(_) => {}
			}
		}
	}
	ContinueRest($current)
}

finish_advance : BatchAcc(state, event, key), Sorted(state, event), U64 -> Advance(state, event, key)
finish_advance = |batch, rules, next_level| {
	activity: batch.activity,
	revisited: batch.revisited,
	self_loops: batch.self_loops,
	deadlocks: batch.deadlocks,
	next_count: batch.next.len(),
	result: More({
		rules,
		index: batch.index,
		graph: batch.graph,
		liveness: batch.liveness,
		found: batch.found,
		state_goals: batch.state_goals,
		step_goals: batch.step_goals,
		seen: batch.seen,
		conditional: batch.conditional,
		sleep_info: batch.sleep_info,
		frontier: batch.next,
		level: next_level,
		deepest: batch.deepest,
		steps: batch.steps,
		budget_stopped: batch.budget_stopped,
		resting: batch.resting,
	}),
}

advance_search : Model.Machine(state, event), Model.Options(state, event, key), SearchState(state, event, key), Activity(key), Bool, (state -> Str), (event -> Str) -> Advance(state, event, key)
	where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
advance_search = |machine, options, search, activity, collect, show_state, show_event| {
	rules = search.rules
	count = machine.rules.len()
	every = effective_verify(options) == EveryStep
	track_reachable = !rules.reachable.is_empty()
	track_liveness = !rules.liveness.is_empty()
	tracking = track_reachable or track_liveness
	wf_words = bs_word_count(rules.weakly_fair.len())
	sf_words = bs_word_count(rules.strongly_fair.len())
	rests = !rules.rest.is_empty()
	(por_active, indep_fn) = match resolve_por(options, rules) {
		Active(fn) => (Bool.True, fn)
		_ => (Bool.False, |_, _| Bool.False)
	}
	var $batch = init_batch_acc(search, activity)
	var $processed = 0.U64
	for node in search.frontier {
		if dedup_len($batch.seen) >= options.max_states {
			if rests {
				match check_boundary(machine, options, rules, search.frontier.drop_first($processed), $batch) {
					DoneRest(done) => return done
					ContinueRest(updated) => {
						$batch = updated
					}
				}
			}
			$batch = { ..$batch, budget_stopped: Bool.True }
			break
		}
		$processed = $processed + 1
		prepared = prepare_node($batch, node, collect, por_active, wf_words, sf_words)
		$batch = prepared.batch
		var $nacc = prepared.nacc
		enabled = (machine.enabled)(node.state)
		if collect {
			$batch = record_enabled_activity($batch, enabled, show_event)
		}
		for event in enabled {
			if por_active and list_contains($nacc.cur_sleep, event) {
				$nacc = { ..$nacc, slept_events: $nacc.slept_events.append(event) }
				if $nacc.spot_check == SpotCheck {
					after = (machine.step)(node.state, event)
					match spot_check_transition({ batch: $batch, nacc: $nacc, machine, key: options.key, independent: indep_fn, trace: node.trace, event, after, rule_count: count }) {
						ContinueSpot(checked_nacc) => {
							$nacc = checked_nacc
						}
						DoneSpot(done) => return done
					}
				}
			} else {
				after = (machine.step)(node.state, event)
				match process_transition($batch, $nacc, options, rules, node, event, after, count, collect, show_state, show_event, search.level, every, track_reachable, track_liveness, por_active, indep_fn) {
					Continue(updated) => {
						$batch = updated.batch
						match spot_check_transition({ batch: $batch, nacc: updated.nacc, machine, key: options.key, independent: indep_fn, trace: node.trace, event, after, rule_count: count }) {
							ContinueSpot(checked_nacc) => {
								$nacc = checked_nacc
							}
							DoneSpot(done) => return done
						}
					}
					DoneAdvance(done) => return done
				}
			}
		}
		if por_active and !$nacc.moved and (rests or (collect and $batch.activity.small)) {
			for slept_ev in $nacc.slept_events {
				if !$nacc.moved {
					after = (machine.step)(node.state, slept_ev)
					(after_id, _) = make_dedup_id(options.key, options.dedup, after)
					if !dedup_id_eq(after_id, node.id_key) {
						$nacc = { ..$nacc, moved: Bool.True }
					}
				}
			}
		}
		$batch = note_rest(finalize_node($batch, $nacc, node, tracking, track_reachable, track_liveness, collect), machine, node, $nacc.moved)
		match check_node_rest($batch, $nacc.moved, rules, options, node, count) {
			ContinueRest(updated) => {
				$batch = updated
			}
			DoneRest(done) => return done
		}
	}
	finish_advance($batch, rules, search.level + 1)
}

## Effectful BFS frontier step for suite exploration: writes tag-28 `"MSNP"`
## crash snapshots into shared memory immediately before user callbacks run.
advance_search_report! : Model.Machine(state, event), Model.Options(state, event, key), SearchState(state, event, key), Activity(key), (state -> Str), (event -> Str) => Advance(state, event, key)
	where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
advance_search_report! = |machine, options, search, activity, show_state, show_event| {
	rules = search.rules
	count = machine.rules.len()
	every = effective_verify(options) == EveryStep
	track_reachable = !rules.reachable.is_empty()
	track_liveness = !rules.liveness.is_empty()
	tracking = track_reachable or track_liveness
	wf_words = bs_word_count(rules.weakly_fair.len())
	sf_words = bs_word_count(rules.strongly_fair.len())
	rests = !rules.rest.is_empty()
	(por_active, indep_fn) = match resolve_por(options, rules) {
		Active(fn) => (Bool.True, fn)
		_ => (Bool.False, |_, _| Bool.False)
	}
	var $batch = init_batch_acc(search, activity)
	var $processed = 0.U64
	for node in search.frontier {
		if dedup_len($batch.seen) >= options.max_states {
			if rests {
				match check_boundary(machine, options, rules, search.frontier.drop_first($processed), $batch) {
					DoneRest(done) => return done
					ContinueRest(updated) => {
						$batch = updated
					}
				}
			}
			$batch = { ..$batch, budget_stopped: Bool.True }
			break
		}
		$processed = $processed + 1
		prepared = prepare_node($batch, node, Bool.True, por_active, wf_words, sf_words)
		$batch = prepared.batch
		var $nacc = prepared.nacc
		state_str = show_state(node.state)
		trace_str = join_trace_lines(node.trace, show_event, msnp_trace_cap)
		depth = node.trace.len()
		emit_msnp!(1, depth, state_str, "", trace_str)
		enabled = (machine.enabled)(node.state)
		$batch = record_enabled_activity($batch, enabled, show_event)
		for event in enabled {
			if por_active and list_contains($nacc.cur_sleep, event) {
				$nacc = { ..$nacc, slept_events: $nacc.slept_events.append(event) }
				if $nacc.spot_check == SpotCheck {
					emit_msnp!(2, depth, state_str, show_event(event), trace_str)
					after = (machine.step)(node.state, event)
					match spot_check_transition({ batch: $batch, nacc: $nacc, machine, key: options.key, independent: indep_fn, trace: node.trace, event, after, rule_count: count }) {
						ContinueSpot(checked_nacc) => {
							$nacc = checked_nacc
						}
						DoneSpot(done) => return done
					}
				}
			} else {
				ev_str = show_event(event)
				emit_msnp!(2, depth, state_str, ev_str, trace_str)
				after = (machine.step)(node.state, event)
				emit_msnp!(3, depth, show_state(after), ev_str, trace_str)
				match process_transition($batch, $nacc, options, rules, node, event, after, count, Bool.True, show_state, show_event, search.level, every, track_reachable, track_liveness, por_active, indep_fn) {
					Continue(updated) => {
						$batch = updated.batch
						match spot_check_transition({ batch: $batch, nacc: updated.nacc, machine, key: options.key, independent: indep_fn, trace: node.trace, event, after, rule_count: count }) {
							ContinueSpot(checked_nacc) => {
								$nacc = checked_nacc
							}
							DoneSpot(done) => return done
						}
					}
					DoneAdvance(done) => return done
				}
			}
		}
		if por_active and !$nacc.moved and (rests or $batch.activity.small) {
			for slept_ev in $nacc.slept_events {
				if !$nacc.moved {
					emit_msnp!(2, depth, state_str, show_event(slept_ev), trace_str)
					after = (machine.step)(node.state, slept_ev)
					(after_id, _) = make_dedup_id(options.key, options.dedup, after)
					if !dedup_id_eq(after_id, node.id_key) {
						$nacc = { ..$nacc, moved: Bool.True }
					}
				}
			}
		}
		$batch = note_rest(finalize_node($batch, $nacc, node, tracking, track_reachable, track_liveness, Bool.True), machine, node, $nacc.moved)
		if rests and !$nacc.moved {
			emit_msnp!(3, depth, state_str, "", trace_str)
		}
		match check_node_rest($batch, $nacc.moved, rules, options, node, count) {
			ContinueRest(updated) => {
				$batch = updated
			}
			DoneRest(done) => return done
		}
	}
	finish_advance($batch, rules, search.level + 1)
}

finish_search : Model.Machine(state, event), Model.Options(state, event, key), SearchState(state, event, key), Activity(key) -> (Model.Report(event), Activity(key))
	where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
finish_search = |machine, options, search, activity| {
	rules = search.rules
	final_activity = if !rules.rest.is_empty() and !search.frontier.is_empty() {
		match check_boundary(machine, options, rules, search.frontier, init_batch_acc(search, activity)) {
			DoneRest({ result: Done(report), activity: complete, .. }) => return (report, complete)
			ContinueRest(updated) => updated.activity
			_ => activity
		}
	} else {
		activity
	}
	track_reachable = !rules.reachable.is_empty()
	track_liveness = !rules.liveness.is_empty()
	seen_count = dedup_len(search.seen)
	is_bounded = search.budget_stopped or !search.frontier.is_empty()
	extent = if search.conditional {
		Conditional
	} else if is_bounded {
		Bounded
	} else {
		Exhausted
	}
	bounded_by_states = search.budget_stopped or (seen_count >= options.max_states and (search.level < options.depth or options.max_states == 0))
	bounded_reason = if !is_bounded {
		None
	} else if bounded_by_states {
		States
	} else {
		Depth
	}
	unreached = waiting(search.state_goals, search.step_goals)
	strands = if (track_reachable) stranded(search.graph, rules.reachable) else []
	unfulfilled = if strands.is_empty() and track_liveness {
		check_liveness(search.liveness, rules.liveness, rules.weakly_fair.len(), rules.strongly_fair.len())
	} else {
		[]
	}
	idle_rules = untriggered(rules.liveness, search.liveness)
	verdict = match strands.first() {
		Ok(strand) => Stranded(strand)
		Err(_) => match unfulfilled.first() {
			Ok(issue) => Unfulfilled(issue)
			Err(_) => match unreached.first() {
				Ok(rule) => Unreached({ rule, extent })
				# What an incomplete search did not see may still happen.
				Err(_) => if is_bounded {
					Holds(extent)
				} else if search.steps == 0 {
					Vacuous({ reason: NoStep })
				} else if !idle_rules.is_empty() {
					Vacuous({ reason: NeverTriggered(idle_rules) })
				} else {
					Holds(extent)
				}
			}
		}
	}
	blamed = match (strands.first(), unfulfilled.first(), options.blame) {
		(Ok(strand), _, FirstRule) => [strand.rule]
		(Ok(_), _, EveryRule) => strands.map(|strand| strand.rule)
		(Err(_), Ok(issue), FirstRule) => [issue.rule]
		(Err(_), Ok(_), EveryRule) => unfulfilled.map(|issue| issue.rule)
		(Err(_), Err(_), _) => []
	}
	({ verdict, states: seen_count, depth: search.deepest, steps: search.steps, blamed, reached: witnesses(search.found, machine.rules.len()), unreached, bounded_reason, resting: search.resting, untriggered: idle_rules }, final_activity)
}

## The `leads_to` rules whose trigger holds in none of these states.
untriggered : List(LivenessRule(state)), List(LivenessNode(event)) -> List(Str)
untriggered = |rules, nodes| {
	var $names = []
	var $place = 0
	for rule in rules {
		place = $place
		waits = match rule.kind {
			LeadsTo(_, _) => Bool.True
			Eventually(_) => Bool.False
		}
		if waits and !nodes.any(|node| node.trigger.get(place) ?? Bool.False) {
			$names = $names.append(rule.name)
		}
		$place = $place + 1
	}
	$names
}

## Keep the first resting state stepped from, which is a nearest one. A key
## may merge states that differ, so equal keys do not show that nothing moved.
note_rest : BatchAcc(state, event, key), Model.Machine(state, event), SearchNode(state, event, key), Bool -> BatchAcc(state, event, key)
	where [state.is_eq : state, state -> Bool]
note_rest = |batch, machine, node, moved| match batch.resting {
	NoneSeen if !moved and resting(machine, node.state) => { ..batch, resting: After(node.trace) }
	_ => batch
}

Activity(key) : {
	expanded : U64,
	events : Dict(Str, EventCoverage),
	goal_hits : Dict(U64, U64),
	small : Bool,
	ids : Index(key),
	states : List({ label : Str, depth : U64 }),
	resting : Set(U64),
	edges : Dict(Edge, U64),
}

EventCoverage : { enabled : U64, taken : U64, self_loops : U64, goals : Set(Str) }

Edge : (U64, U64, Str)

empty_activity : [Exact, Fingerprint128(key -> (U64, U64))] -> Activity(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
empty_activity = |dedup| {
	expanded: 0,
	events: Dict.empty(),
	goal_hits: Dict.empty(),
	small: Bool.True,
	ids: empty_index(dedup),
	states: [],
	resting: Set.empty(),
	edges: Dict.empty(),
}

empty_event : EventCoverage
empty_event = { enabled: 0, taken: 0, self_loops: 0, goals: Set.empty() }

record_enabled : Activity(key), Str -> Activity(key)
record_enabled = |activity, name| {
	previous = activity.events.get(name) ?? empty_event
	{ ..activity, events: activity.events.insert(name, { ..previous, enabled: previous.enabled + 1 }) }
}

record_transition : Activity(key), SearchNode(state, event, key), state, DedupId(key), Bool, U64, (state -> Str), Str, U64 -> Activity(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
record_transition = |activity, node, after, after_id, new, next_id, show_state, name, next_depth| {
	previous = activity.events.get(name) ?? empty_event
	loops = previous.self_loops + (
		if dedup_id_eq(after_id, node.id_key) {
			1
		} else {
			0
		}
	)
	events = activity.events.insert(name, { ..previous, taken: previous.taken + 1, self_loops: loops })
	if !activity.small {
		return { ..activity, events }
	}
	if new and next_id >= 40 {
		return {
			expanded: activity.expanded,
			events,
			goal_hits: activity.goal_hits,
			small: Bool.False,
			ids: empty_index_like(activity.ids),
			states: [],
			resting: Set.empty(),
			edges: Dict.empty(),
		}
	}
	ids = if new {
		index_insert(activity.ids, after_id, next_id)
	} else {
		activity.ids
	}
	states = if new {
		activity.states.append({ label: show_state(after), depth: next_depth })
	} else {
		activity.states
	}
	to = match index_get(ids, after_id) {
		Ok(found_id) => found_id
		Err(_) => 0
	}
	edge = (node.id, to, name)
	edges = activity.edges.insert(edge, (activity.edges.get(edge) ?? 0) + 1)
	{ ..activity, events, ids, states, edges }
}

record_goal_hits : Activity(key), Str, List((U64, Str)) -> Activity(key)
record_goal_hits = |activity, name, hits| {
	if hits.is_empty() {
		return activity
	}
	previous = activity.events.get(name) ?? empty_event
	var $goals = previous.goals
	var $counts = activity.goal_hits
	for (id, goal) in hits {
		$goals = $goals.insert(goal)
		$counts = $counts.insert(id, ($counts.get(id) ?? 0) + 1)
	}
	{ ..activity, events: activity.events.insert(name, { ..previous, goals: $goals }), goal_hits: $counts }
}

no_fields : state -> List({ key : Str, value : Str })
no_fields = |_| []

emit_search_notes! : Model.Options(state, event, key), Sorted(state, event), KeyKind, Bool => {}
emit_search_notes! = |options, rules, key_kind, conditional| {
	if is_fingerprint128(options.dedup) {
		Telemetry.row!(
			29,
			[
				("severity", Telemetry.string("caveat")),
				("code", Telemetry.string("probabilistic_state_dedup")),
				("message", Telemetry.string("Fingerprint128 can merge distinct states. EveryStep checks reached states only. Confirm with exact deduplication.")),
				("trust_level", Telemetry.string("caveat")),
			],
		)
	}
	if key_kind == CustomKey and options.key_mode == AssumeSymmetry {
		Telemetry.row!(
			29,
			[
				("severity", Telemetry.string("caveat")),
				("code", Telemetry.string("symmetry_assumed")),
				("message", Telemetry.string("Symmetry requested. Validate the quotient against full-state search. Temporal, resting and POR checks still require state identity.")),
				("trust_level", Telemetry.string("caveat")),
			],
		)
	}
	if key_kind == CustomKey and effective_verify(options) == NewStates {
		Telemetry.row!(
			29,
			[
				("severity", Telemetry.string("caveat")),
				("code", Telemetry.string("custom_key_new_states_verify")),
				("message", Telemetry.string("`verify: NewStates` with a custom `key` skips state rule checks on transitions to already-seen keys. Use `verify: EveryStep` or `Model.explore_exact_target` for full-state keys.")),
				("trust_level", Telemetry.string("caveat")),
			],
		)
	}
	match resolve_por(options, rules) {
		Active(_) if !conditional => Telemetry.row!(
			29,
			[
				("severity", Telemetry.string("info")),
				("code", Telemetry.string("por_validated")),
				("message", Telemetry.string("Unreduced independence validation exhausted the reachable states.")),
				("trust_level", Telemetry.string("full")),
			],
		)
		Active(_) => {
			Telemetry.row!(
				29,
				[
					("severity", Telemetry.string("caveat")),
					("code", Telemetry.string("por_active")),
					("message", Telemetry.string("Sleep sets prune interleavings. Inline diamond checks cover expanded states. Exhaustive validation requires ValidateIndependent with sufficient bounds.")),
					("trust_level", Telemetry.string("caveat")),
				],
			)
		}
		AutoDisabled(reasons) => {
			reason_list = Str.join_with(reasons, ", ")
			Telemetry.row!(
				29,
				[
					("severity", Telemetry.string("info")),
					("code", Telemetry.string("por_auto_disabled")),
					("message", Telemetry.string("Sleep-set partial-order reduction (`independent`) was automatically disabled because the search uses ${reason_list}.")),
					("trust_level", Telemetry.string("full")),
				],
			)
		}
		Disabled => {}
	}
}

explore_report_with! : Model.ExploreTarget(state, event, key), KeyKind => U8
	where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
explore_report_with! = |config, key_kind| {
	machine = config.machine
	options = config.options
	rules = sorted(machine.rules)
	init_activity = empty_activity(options.dedup)
	emit_msnp!(0, 0, (config.show_state)(machine.init), "", "")
	var $search = match seed_search(machine, options, key_kind) {
		Ok(search) => search
		Err(report) => {
			frontier_row!(0, 1, 0, 0, 0)
			return report_search!(config, report, init_activity, "null")
		}
	}
	emit_search_notes!(options, rules, key_kind, $search.conditional)
	var $initial_hits = Dict.empty()
	for goal in $search.found {
		$initial_hits = $initial_hits.insert(goal.id, 1)
	}
	(init_id, _) = make_dedup_id(options.key, options.dedup, machine.init)
	var $activity = {
		..init_activity,
		ids: index_insert(empty_index(options.dedup), init_id, 0),
		states: [{ label: (config.show_state)(machine.init), depth: 0 }],
		goal_hits: $initial_hits,
	}
	while $search.level < options.depth and !$search.frontier.is_empty() and !$search.budget_stopped and dedup_len($search.seen) < options.max_states {
		level = $search.level
		count = $search.frontier.len()
		advanced = advance_search_report!(machine, options, $search, $activity, config.show_state, config.show_event)
		$activity = advanced.activity
		frontier_row!(level, count, advanced.revisited, advanced.self_loops, advanced.deadlocks)
		match advanced.result {
			More(next) => {
				$search = next
			}
			Done(report) => {
				if advanced.next_count > 0 {
					frontier_row!(level + 1, advanced.next_count, 0, 0, 0)
				}
				return report_search!(config, report, $activity, "null")
			}
		}
	}
	(report, final_activity) = finish_search(machine, options, $search, $activity)
	if !$search.frontier.is_empty() {
		deadlocks = match report.verdict {
			Deadlock(_) => 1
			_ => 0
		}
		frontier_row!($search.level, $search.frontier.len(), 0, 0, deadlocks)
	}

	extent = match search_extent(report) {
		Searched(value) => Telemetry.string(Str.inspect(value))
		StoppedEarly => "null"
	}
	report_search!(config, report, final_activity, extent)
}

## How much of the reachable graph a finished report speaks for. A search that
## ended at a broken rule left the rest of the graph unvisited.
search_extent : Model.Report(event) -> [Searched(Model.Extent), StoppedEarly]
search_extent = |report| match report.verdict {
	Holds(extent) => Searched(extent)
	Vacuous(_) => Searched(Exhausted)
	Unreached({ extent, .. }) => Searched(extent)
	Stranded(_) | Unfulfilled(_) => Searched(if (report.bounded_reason == None) Exhausted else Bounded)
	_ => StoppedEarly
}

## The verdict of a check that no visited state or step broke. Only a search
## of the whole graph shows that the rule holds.
unbroken_verdict : [Searched(Model.Extent), StoppedEarly] -> Str
unbroken_verdict = |extent| match extent {
	Searched(Exhausted) => "held"
	Searched(Bounded) => "bounded"
	Searched(Conditional) => "conditional"
	StoppedEarly => "unchecked"
}

## The verdict of a goal that no visited state or step met. Only a search of
## the whole graph shows that nothing reaches it.
unmet_verdict : [Searched(Model.Extent), StoppedEarly] -> Str
unmet_verdict = |extent| if (extent == Searched(Exhausted)) "unreached" else "unreached_bounded"

# Only an exhaustive search supports a verdict about every reachable state.
expect [Searched(Exhausted), Searched(Bounded), Searched(Conditional), StoppedEarly].map(unbroken_verdict) == ["held", "bounded", "conditional", "unchecked"]

expect [Searched(Exhausted), Searched(Bounded), Searched(Conditional), StoppedEarly].map(unmet_verdict) == ["unreached", "unreached_bounded", "unreached_bounded", "unreached_bounded"]

frontier_row! : U64, U64, U64, U64, U64 => {}
frontier_row! = |depth, count, revisited, self_loops, deadlocks| Telemetry.row!(
	2,
	[
		("depth", depth.to_str()),
		("new_states", count.to_str()),
		("revisited_transitions", revisited.to_str()),
		("self_loops", self_loops.to_str()),
		("deadlocks", deadlocks.to_str()),
	],
)

report_search! : Model.ExploreTarget(state, event, key), Model.Report(event), Activity(key), Str => U8
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
report_search! = |config, report, activity, extent| {
	(verdict, status, failure, cycle_start_step) = match report.verdict {
		Vacuous(_) => ("Vacuous", 1, NoFailure, "null")
		Holds(Exhausted) => ("Holds", 0, NoFailure, "null")
		Holds(_) if report.steps == 0 => ("Holds", 1, NoFailure, "null")
		Holds(Bounded) => ("Holds", 4, NoFailure, "null")
		Holds(Conditional) => ("Holds", 1, NoFailure, "null")
		KeyCollision({ trace }) => {
			Telemetry.row!(
				29,
				[
					("severity", Telemetry.string("error")),
					("code", Telemetry.string("model_key_collision")),
					("message", Telemetry.string("Distinct states share a search key. Use full-state equality.")),
					("trust_level", Telemetry.string("degraded")),
				],
			)
			("KeyCollision", 3, Failure({ rule: "key collision", trace, stem_len: 0, is_lasso: Bool.False }), "null")
		}
		Unreached(_) => ("Unreached", 1, NoFailure, "null")
		Violated(issue) => ("Violated", 2, Failure({ rule: issue.rule, trace: issue.trace, stem_len: 0, is_lasso: Bool.False }), "null")
		Deadlock(issue) => ("Deadlock", 2, Failure({ rule: issue.rule, trace: issue.trace, stem_len: 0, is_lasso: Bool.False }), "null")
		Stranded(issue) => ("Stranded", 2, Failure({ rule: issue.rule, trace: issue.trace, stem_len: 0, is_lasso: Bool.False }), "null")
		Unfulfilled({ rule, stem, cycle }) => (
			"Unfulfilled",
			2,
			Failure({ rule, trace: stem.concat(cycle), stem_len: stem.len(), is_lasso: !cycle.is_empty() }),
			if cycle.is_empty() {
				"null"
			} else {
				(stem.len() + 1).to_str()
			},
		)
		PorUnsound({ kind, trace, first, second }) => {
			first_str = (config.show_event)(first)
			second_str = (config.show_event)(second)
			kind_str = independence_failure_name(kind)
			Telemetry.row!(
				29,
				[
					("severity", Telemetry.string("error")),
					("code", Telemetry.string("por_unsound")),
					("message", Telemetry.string("Sleep-set partial-order reduction (`independent`) failed independence validation (${kind_str}) for (${first_str}, ${second_str}) after ${trace.len().to_str()} steps.")),
					("trust_level", Telemetry.string("degraded")),
				],
			)
			("PorUnsound", 2, Failure({ rule: "independent (${kind_str}: ${first_str}, ${second_str})", trace, stem_len: 0, is_lasso: Bool.False }), "null")
		}
	}
	bounded_reason = match report.bounded_reason {
		None => "null"
		Depth => Telemetry.string("max_steps")
		States => Telemetry.string("max_states")
	}
	dedup_mode = match config.options.dedup {
		Exact => "Exact"
		Fingerprint128(_) => "Fingerprint128"
	}
	(por_mode, por_disabled_reason) = match resolve_por(config.options, sorted(config.machine.rules)) {
		Active(_) => ("active", "null")
		Disabled => ("disabled", "null")
		AutoDisabled(reasons) => ("auto_disabled", Telemetry.string(Str.join_with(reasons, ", ")))
	}
	Telemetry.row!(
		1,
		[
			("mode", Telemetry.string("bfs_search")),
			("verdict", Telemetry.string(verdict)),
			("extent", extent),
			("bounded_reason", bounded_reason),
			("cycle_start_step", cycle_start_step),
			("depth_limit", Telemetry.unsigned(config.options.depth)),
			("max_depth_reached", report.depth.to_str()),
			("total_states", report.states.to_str()),
			("total_steps", report.steps.to_str()),
			("verify_mode", Telemetry.string(Str.inspect(effective_verify(config.options)))),
			("blame_mode", Telemetry.string(Str.inspect(config.options.blame))),
			("dedup_mode", Telemetry.string(dedup_mode)),
			("por_mode", Telemetry.string(por_mode)),
			("por_disabled_reason", por_disabled_reason),
			("paired_target_name", Telemetry.string(config.paired_target_name)),
		],
	)
	match failure {
		NoFailure => report_idle!(config, report)
		Failure(_) => {}
	}
	report_rules!(config, report, failure, verdict, activity.goal_hits)
	report_events!(config.show_event, config.events, activity, failure)
	if activity.small {
		report_edges!(config, activity, failure, verdict == "Stranded")
	}
	status
}

## Say what a search without a failure leaves open: that nothing happened, a
## trigger that never held, a place to stop that no rule judges, and events
## that could be dead without anyone noticing.
report_idle! : Model.ExploreTarget(state, event, key), Model.Report(event) => {}
report_idle! = |config, report| {
	exhausted = report.bounded_reason == None
	if report.steps == 0 {
		reason = if exhausted {
			"No event is enabled in `init`, so no step was taken and nothing was tested. Check `init` and `enabled`."
		} else {
			"The limits stopped the search before its first step, so nothing was tested. Raise `depth` or `max_states`."
		}
		note!("caveat", "no_step_taken", reason, [])
	}
	if !report.untriggered.is_empty() {
		message = if exhausted {
			"No reachable state meets the trigger of ${quoted(report.untriggered)}, so nothing had to follow. Correct the trigger, or make the machine reach it."
		} else {
			"No visited state meets the trigger of ${quoted(report.untriggered)}, so nothing had to follow. Raise the limits, or check the trigger."
		}
		note!("caveat", "trigger_never_held", message, [("rules", json_names(report.untriggered))])
	}
	names_rest = config.machine.rules.any(
		|rule| match rule {
			AtRest(_, _) => Bool.True
			_ => Bool.False
		},
	)
	match report.resting {
		After(trace) if !names_rest and report.steps > 0 => {
			events = trace.map(config.show_event)
			path = if events.is_empty() {
				"in `init`"
			} else {
				"after ${Str.join_with(events, ", ")}"
			}
			note!("info", "resting_state", "The machine can stop for good ${path}, and no `at_rest` rule says whether it may. Add one to have every stop judged.", [("trace", json_names(events))])
		}
		_ => {}
	}
	if config.events.is_empty() {
		note!("info", "events_not_listed", "No `events` list was given, so an event that is never enabled is not reported.", [])
	}
}

note! : Str, Str, Str, List((Str, Str)) => {}
note! = |severity, code, message, details| Telemetry.row!(
	29,
	[
		("severity", Telemetry.string(severity)),
		("code", Telemetry.string(code)),
		("message", Telemetry.string(message)),
		("trust_level", Telemetry.string(if (severity == "info") "full" else "caveat")),
		("details", json_object(details)),
	],
)

note_no_step! : () => {}
note_no_step! = || note!("caveat", "no_step_taken", "No action can happen in `init`, so no step was taken and nothing was tested. Check `init` and the guards.", [])

## Say which actions no run was found to take. Induction looks at every state
## the rules allow, so the proof does not know which of them a run visits.
note_not_reached! : List(U64), [Steps(U64), AllSteps], List(SymbolicModel.ActionVacuity(event)), (event -> Str) => {}
note_not_reached! = |indexes, looked_within, samples, show_event| {
	if indexes.is_empty() {
		return {}
	}
	named = indexes.map(
		|index| match samples.get(index) {
			Ok({ event_sample: Sample(event), .. }) => "${index.to_str()} (${show_event(event)})"
			_ => index.to_str()
		},
	)
	who = Str.join_with(named, ", ")
	(message, steps) = match looked_within {
		AllSteps => ("No run from `init` ever takes action ${who}: every state that a run can reach was visited. The rules allow a state in which it could happen, so it is not counted as a fault. Check its guard.", "null")
		Steps(count) => ("No run from `init` was found to take action ${who}, in a search of every run of at most ${count.to_str()} ${if (count == 1) "step" else "steps"}. A longer run may take it. Declare a `step_sometimes` goal and pass `check_goals: CheckWithin(depth)` to look further.", count.to_str())
	}
	note!(
		"info",
		"action_not_reached",
		message,
		[("actions", Telemetry.array(indexes.map(|index| index.to_str()))), ("steps", steps)],
	)
}

json_names : List(Str) -> Str
json_names = |names| Telemetry.array(names.map(Telemetry.string))

## A JSON object from names to values that are JSON already.
json_object : List((Str, Str)) -> Str
json_object = |fields| "{${Str.join_with(fields.map(|(name, value)| "${Telemetry.string(name)}:${value}"), ",")}}"

Failure(event) : [NoFailure, Failure({ rule : Str, trace : List(event), stem_len : U64, is_lasso : Bool })]

RuleRole : [Check, Goal, Assumption]

rule_meta : Model.Rule(state, event, truth) -> (Str, Str, RuleRole)
rule_meta = |rule| match rule {
	Always(label, _) => ("always", label, Check)
	StepAlways(label, _) => ("step_always", label, Check)
	AtRest(label, _) => ("at_rest", label, Check)
	AlwaysReachable(label, _) => ("always_reachable", label, Check)
	Eventually(label, _) => ("eventually", label, Check)
	LeadsTo(label, _, _) => ("leads_to", label, Check)
	WeaklyFair(label, _) => ("weakly_fair", label, Assumption)
	StronglyFair(label, _) => ("strongly_fair", label, Assumption)
	Sometimes(label, _) => ("sometimes", label, Goal)
	StepSometimes(label, _) => ("step_sometimes", label, Goal)
}

emit_rule_row! : Str, Str, Str, Str, Bool, Str => {}
emit_rule_row! = |name, kind, verdict, hit_count, blamed, trace_id| Telemetry.row!(
	3,
	[
		("name", Telemetry.string(name)),
		("rule_kind", Telemetry.string(kind)),
		("verdict", Telemetry.string(verdict)),
		("hit_count", hit_count),
		("blamed", Telemetry.boolean(blamed)),
		("shortest_trace_id", trace_id),
	],
)

report_rules! : Model.ExploreTarget(state, event, key), Model.Report(event), Failure(event), Str, Dict(U64, U64) => {}
report_rules! = |config, report, failure, result, goal_hits| {
	extent = search_extent(report)
	# These verdicts end at a state the search asked `enabled` about.
	failure_expanded = match report.verdict {
		Deadlock(_) | Stranded(_) | Unfulfilled(_) => Bool.True
		_ => Bool.False
	}
	match failure {
		Failure({ rule, trace, stem_len, is_lasso }) => report_trace!(config, 1, rule, "counterexample", trace, report.blamed, stem_len, is_lasso, failure_expanded)
		NoFailure => {}
	}
	var $id = 2
	for met in report.reached {
		report_trace!(config, $id, met.rule, "goal_witness", met.trace, [met.rule], 0, Bool.False, extent == Searched(Exhausted))
		$id = $id + 1
	}
	var $rule_index = 0
	var $trace_index = 2.U64
	names = rule_names(config.machine.rules)
	for rule in config.machine.rules {
		name = names.get($rule_index) ?? ""
		(kind, _, role) = rule_meta(rule)
		blamed = report.blamed.contains(name)
		(primary, failed) = match failure {
			Failure(issue) => (issue.rule == name, Bool.True)
			NoFailure => (Bool.False, Bool.False)
		}
		count = goal_hits.get($rule_index) ?? 0
		(verdict, hit_count, trace_id) = match role {
			Assumption => ("assumption", "null", "null")
			Goal => if count > 0 {
				witness_id = $trace_index
				$trace_index = $trace_index + 1
				("reached", count.to_str(), witness_id.to_str())
			} else {
				(unmet_verdict(extent), "0", "null")
			}
			Check => if blamed {
				(
					if result == "Stranded" {
						"stranded"
					} else if result == "Unfulfilled" {
						"unfulfilled"
					} else {
						"violated"
					},
					"1",
					if primary {
						"1"
					} else {
						"null"
					},
				)
			} else if failed {
				("unchecked", "null", "null")
			} else if extent == Searched(Exhausted) and report.untriggered.contains(name) {
				("vacuous", "null", "null")
			} else {
				(unbroken_verdict(extent), "null", "null")
			}
		}
		emit_rule_row!(name, kind, verdict, hit_count, blamed, trace_id)
		$rule_index = $rule_index + 1
	}
}

report_events! : (event -> Str), List(event), Activity(key), Failure(event) => {}
report_events! = |show_event, events, activity, failure| {
	var $seen = Set.empty()
	for name in events.map(show_event).concat(activity.events.keys()) {
		if !$seen.contains(name) {
			$seen = $seen.insert(name)
			totals = activity.events.get(name) ?? empty_event
			goals = totals.goals.to_list()
			failed = match failure {
				Failure(issue) => if ends_with_event(issue.trace, show_event, name) {
					[issue.rule]
				} else {
					[]
				}
				NoFailure => []
			}
			Telemetry.row!(
				4,
				[
					("event_name", Telemetry.string(name)),
					("times_enabled", totals.enabled.to_str()),
					("times_taken", totals.taken.to_str()),
					("times_disabled", (activity.expanded - totals.enabled).to_str()),
					("self_loops", totals.self_loops.to_str()),
					("rules_violated_json", json_words(failed)),
					("rules_reached_json", json_words(goals)),
				],
			)
		}
	}
}

ends_with_event : List(event), (event -> Str), Str -> Bool
ends_with_event = |trace, show_event, name| match trace.last() {
	Ok(event) => show_event(event) == name
	Err(_) => Bool.False
}

step_trace_purpose : Str, Bool, U64, U64 -> Str
step_trace_purpose = |purpose, is_lasso, stem_len, step_idx| {
	if !is_lasso {
		purpose
	} else if step_idx == 0 {
		if (stem_len > 0) "lasso_stem" else "lasso_cycle"
	} else if step_idx <= stem_len {
		"lasso_stem"
	} else {
		"lasso_cycle"
	}
}

## `last_expanded` says that the search asked `enabled` about the state the
## trace ends in. Every earlier state was expanded to take the next step.
report_trace! : Model.ExploreTarget(state, event, key), U64, Str, Str, List(event), List(Str), U64, Bool, Bool => {}
report_trace! = |config, trace_id, rule, purpose, trace, triggered, stem_len, is_lasso, last_expanded| {
	machine = config.machine
	var $before = machine.init
	var $step_idx = 0
	empty = if trace.is_empty() {
		triggered
	} else {
		[]
	}
	trace_row!(config, trace_id, rule, step_trace_purpose(purpose, is_lasso, stem_len, $step_idx), $step_idx, "null", $before, $before, empty, last_expanded or !trace.is_empty())
	for event in trace {
		$step_idx = $step_idx + 1
		after = (machine.step)($before, event)
		hits = if $step_idx == trace.len() {
			triggered
		} else {
			[]
		}
		trace_row!(config, trace_id, rule, step_trace_purpose(purpose, is_lasso, stem_len, $step_idx), $step_idx, Telemetry.string((config.show_event)(event)), $before, after, hits, last_expanded or $step_idx < trace.len())
		$before = after
	}
}

emit_trace_step_row! : U64, Str, Str, U64, Str, Str, List(Field), Str, List(Field), List(Str), List(Str), Str, List(Str) => {}
emit_trace_step_row! = |trace_id, purpose, rule, index, event, before_sum, before_fields, after_sum, after_fields, enabled, disabled, enabled_state, triggered| Telemetry.row!(
	5,
	[
		("trace_id", trace_id.to_str()),
		("trace_purpose", Telemetry.string(purpose)),
		("rule_name", Telemetry.string(rule)),
		("step_idx", index.to_str()),
		("event_name", event),
		("state_before_json", state_json(before_sum, before_fields)),
		("state_after_json", state_json(after_sum, after_fields)),
		("diff_json", state_diff(before_fields, after_fields)),
		("enabled_events_json", json_words(enabled)),
		("disabled_events_json", json_words(disabled)),
		("rules_triggered_json", json_words(triggered)),
		("enabled_state", enabled_state),
	],
)

## The events listed are those of the state after the step. `enabled` need not
## accept a state that broke a rule, and a crash there would replace the
## finding, so a state the search never expanded is not asked: the row then
## lists the events of the state before, or none at the start of a trace.
trace_row! : Model.ExploreTarget(state, event, key), U64, Str, Str, U64, Str, state, state, List(Str), Bool => {}
trace_row! = |config, trace_id, rule, purpose, index, event, before, after, triggered, after_expanded| {
	before_fields = (config.state_fields)(before)
	after_fields = (config.state_fields)(after)
	(enabled, disabled) = if index == 0 and !after_expanded {
		([], [])
	} else {
		listed = (config.machine.enabled)(if (after_expanded) after else before).map(config.show_event)
		(listed, config.events.map(config.show_event).drop_if(|name| listed.contains(name)))
	}
	emit_trace_step_row!(
		trace_id,
		purpose,
		rule,
		index,
		event,
		(config.show_state)(before),
		before_fields,
		(config.show_state)(after),
		after_fields,
		enabled,
		disabled,
		if (after_expanded) Telemetry.string("after") else "null",
		triggered,
	)
}

Field : { key : Str, value : Str }

state_json : Str, List(Field) -> Str
state_json = |summary, fields| Telemetry.string(
	Telemetry.object([
		("summary", Telemetry.string(summary)),
		("fields", Telemetry.object(fields.map(|{ key, value }| (key, Telemetry.string(value))))),
	]),
)

state_diff : List(Field), List(Field) -> Str
state_diff = |before, after| {
	var $changes = []
	for field in before {
		match after.find_first(|next| next.key == field.key) {
			Ok(next) => {
				if next.value != field.value {
					$changes = $changes.append((field.key, Telemetry.array([Telemetry.string(field.value), Telemetry.string(next.value)])))
				}
			}
			Err(_) => {
				$changes = $changes.append((field.key, Telemetry.array([Telemetry.string(field.value), "null"])))
			}
		}
	}
	for field in after {
		if !before.any(|previous| previous.key == field.key) {
			$changes = $changes.append((field.key, Telemetry.array(["null", Telemetry.string(field.value)])))
		}
	}
	Telemetry.string(Telemetry.object($changes))
}

json_words : List(Str) -> Str
json_words = |words| Telemetry.string(Telemetry.array(words.map(Telemetry.string)))

report_edges! : Model.ExploreTarget(state, event, key), Activity(key), Failure(event), Bool => {}
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
report_edges! = |config, activity, failure, is_stranded| {
	var $before = config.machine.init
	var $path = Set.empty()
	path_trace = match failure {
		Failure(issue) => issue.trace
		NoFailure => []
	}
	key = config.options.key
	dedup = config.options.dedup
	for event in path_trace {
		after = (config.machine.step)($before, event)
		(from_id, _) = make_dedup_id(key, dedup, $before)
		(to_id, _) = make_dedup_id(key, dedup, after)
		from = match index_get(activity.ids, from_id) {
			Ok(found_id) => found_id
			Err(_) => 0
		}
		to = match index_get(activity.ids, to_id) {
			Ok(found_id) => found_id
			Err(_) => 0
		}
		$path = $path.insert((from, to, (config.show_event)(event)))
		$before = after
	}
	edges = activity.edges.keys()
	component = if is_stranded {
		(at_id, _) = make_dedup_id(key, dedup, $before)
		at = match index_get(activity.ids, at_id) {
			Ok(found_id) => found_id
			Err(_) => 0
		}
		incoming = reachable_ids(at, edges.map(|(from, to, _)| (to, from)))
		forward = reachable_ids(at, edges.map(|(from, to, _)| (from, to)))
		incoming.to_list().keep_if(|id| forward.contains(id))
	} else {
		[]
	}
	for (from, to, name) in edges {
		source = activity.states.get(from) ?? { label: "", depth: 0 }
		destination = activity.states.get(to) ?? { label: "", depth: 0 }
		Telemetry.row!(
			6,
			[
				("from_state_id", Telemetry.string(from.to_str())),
				("from_label", Telemetry.string(source.label)),
				("from_depth", source.depth.to_str()),
				("to_state_id", Telemetry.string(to.to_str())),
				("to_label", Telemetry.string(destination.label)),
				("to_depth", destination.depth.to_str()),
				("event_name", Telemetry.string(name)),
				("transition_count", (activity.edges.get((from, to, name)) ?? 0).to_str()),
				("is_init", Telemetry.boolean(from == 0)),
				("is_at_rest", Telemetry.boolean(activity.resting.contains(to))),
				("is_stranded_scc", Telemetry.boolean(component.contains(to))),
				("on_counterexample", Telemetry.boolean($path.contains((from, to, name)))),
			],
		)
	}
}

reachable_ids : U64, List((U64, U64)) -> Set(U64)
reachable_ids = |start, edges| {
	var $visited = Set.empty().insert(start)
	var $pending = [start]
	while !$pending.is_empty() {
		current = $pending.last() ?? start
		$pending = $pending.drop_last(1)
		for (from, to) in edges {
			if from == current and !$visited.contains(to) {
				$visited = $visited.insert(to)
				$pending = $pending.append(to)
			}
		}
	}
	$visited
}

step_report : Model.Machine(state, event), state -> { verdict : Model.StepVerdict(event), steps : U64, outside_index : U64, after : [None, Some(state)] }
	where [state.is_eq : state, state -> Bool]
step_report = |machine, state| {
	rules = sorted(machine.rules)
	match first_broken_indexed(rules.always, state) {
		Broken({ index, rule }) => {
			return {
				verdict: Outside({ rule: rule }),
				steps: 0,
				outside_index: index,
				after: None,
			}
		}
		Fine => {}
	}
	options = (machine.enabled)(state)
	var $moved = Bool.False
	var $reached = reached(rules.goals, state, [])
	var $steps = 0
	for event in options {
		$steps = $steps + 1
		next = (machine.step)(state, event)
		step = { before: state, event, after: next }
		either_broken = match first_broken(rules.always, next) {
			Fine => first_broken(rules.step_always, step)
			Broken(rule) => Broken(rule)
		}
		match either_broken {
			Broken(rule) => {
				return { verdict: Broken({ rule, event }), steps: $steps, outside_index: 0, after: Some(next) }
			}
			Fine => {}
		}
		$reached = reached(rules.step_goals, step, reached(rules.goals, next, $reached))
		if !$moved and next != state {
			$moved = Bool.True
		}
	}
	if !$moved {
		match first_broken(rules.rest, state) {
			Broken(rule) => {
				return {
					verdict: Stuck({ rule: rule }),
					steps: $steps,
					outside_index: 0,
					after: None,
				}
			}
			Fine => {}
		}
	}
	{ verdict: Preserved({ events: $steps, reached: $reached }), steps: $steps, outside_index: 0, after: None }
}

first_broken_indexed : List(Held(subject)), subject -> [Fine, Broken({ index : U64, rule : Str })]
first_broken_indexed = |rules, subject| {
	var $idx = 0
	for rule in rules {
		if !(rule.test)(subject) {
			return Broken({ index: $idx, rule: rule.name })
		}
		$idx = $idx + 1
	}
	Fine
}

## Pack the mode and path length into the hosted event tag. An empty payload
## avoids allocations in the per-input fuzz loop.
fuzz_coverage! : [Walk, Apply, Step, Outside], U64 => {}
fuzz_coverage! = |mode, steps| {
	kind : U32
	kind = match mode {
		Walk => 24
		Apply => 25
		Step => 26
		Outside => 27
	}
	length = U64.min(steps, 16_777_215).to_u32_wrap()
	Telemetry.emit!(length.shl_wrap(8).bitwise_or(kind), [])
}

## Which check a discrepancy comes from, without the state and event it was
## found on.
discrepancy_name : Model.Discrepancy(state, event) -> Str
discrepancy_name = |discrepancy| match discrepancy {
	InitMismatch(_) => "initial state"
	StateOutsideDomain(_) => "state outside its domain"
	EventOutsideDomain(_) => "event outside its domain"
	HelperMismatch({ helper, .. }) => "helper ${Str.inspect(helper)}"
	InvalidActionIndex(_) => "action index"
	GuardMismatch(_) => "guard"
	StepMismatch(_) => "step"
	AtRestMismatch(_) => "at_rest"
	RuleMismatch({ kind, rule, .. }) => "rule ${kind} ${rule}"
	RuleInventoryMismatch({ kind, rule, .. }) => "rule inventory ${kind} ${rule}"
	SymbolicInvariantViolated({ rule, .. }) => "symbolic invariant ${rule}"
	SymbolicCrashed({ context, .. }) => "symbolic crash in ${context}"
}

## Tell the runner that a walk chose among more events than a byte can tell
## apart, so that its result says which events were left out.
note_walk_choices! : U64 => {}
note_walk_choices! = |listed| {
	if listed > byte_choices {
		Telemetry.emit!(U64.min(listed, 16_777_215).to_u32_wrap().shl_wrap(8).bitwise_or(31), [])
	}
}

## Keep an input that broke no rule, and tell the runner which goals it met.
kept! : List(Str) => Fuzz.Outcome
kept! = |met| {
	for goal in met {
		Star.mark!(goal)
	}
	Fuzz.keep
}

## What `check` remembers a state by: all of it.
itself : state -> state
itself = |state| state

## A rule as the engines hold it: its place in the machine's list, its name
## and its test. What it is about, and what it demands, is told by the list
## it was sorted into.
Held(subject) : { id : U64, name : Str, test : subject -> Bool }

## A liveness rule held in declaration order.
LivenessRule(state) : {
	id : U64,
	name : Str,
	kind : [Eventually(state -> Bool), LeadsTo(state -> Bool, state -> Bool)],
}

## A machine's rules, sorted by kind.
Sorted(state, event) : {
	always : List(Held(state)),
	goals : List(Held(state)),
	rest : List(Held(state)),
	reachable : List(Held(state)),
	liveness : List(LivenessRule(state)),
	weakly_fair : List(Held(event)),
	strongly_fair : List(Held(event)),
	step_always : List(Held(Model.Transition(state, event))),
	step_goals : List(Held(Model.Transition(state, event))),
}

# The public path and telemetry formats use names as identities. Reserve
# every supplied name before allocating unique labels for duplicates.
rule_names : List(Model.Rule(state, event, Bool)) -> List(Str)
rule_names = |rules| {
	var $reserved = Set.empty()
	var $duplicates = Set.empty()
	for rule in rules {
		(_, raw, _) = rule_meta(rule)
		if $reserved.contains(raw) {
			$duplicates = $duplicates.insert(raw)
		}
		$reserved = $reserved.insert(raw)
	}
	var $names = []
	for rule in rules {
		(_, raw, _) = rule_meta(rule)
		var $label = raw
		if $duplicates.contains(raw) {
			$label = "${raw} [rule ${($names.len() + 1).to_str()}]"
			while $reserved.contains($label) {
				$label = "${$label}#"
			}
			$reserved = $reserved.insert($label)
		}
		$names = $names.append($label)
	}
	$names
}

## A rule's test as the engines hold it: taken through a `Box`.
##
## This works around a fault in the Roc compiler's lambda-set specialization,
## the default of `roc build`. A top-level list of closures that two
## expressions each extend with the same number of closures of their own is
## compiled once for both, and one of the two then calls the wrong closures.
## Two machines in one suite that shared a top-level list of rules had one
## machine's rules checked with another rule's test under the right rule's
## name, so a compiled target passed a run that broke a rule, and `roc test`
## did not. A closure that goes through a `Box` is held as a plain function
## value from where it is made, which the fault does not reach. The suite
## in `tests/targets/fixtures/modelSharedRules.roc` fails without this.
erased : (subject -> truth) -> (subject -> truth)
erased = |test| Box.unbox(Box.box(test))

sorted : List(Model.Rule(state, event, Bool)) -> Sorted(state, event)
sorted = |rules| {
	var $always = []
	var $goals = []
	var $rest = []
	var $reachable = []
	var $liveness = []
	var $weakly_fair = []
	var $strongly_fair = []
	var $step_always = []
	var $step_goals = []
	var $id = 0
	names = rule_names(rules)
	for rule in rules {
		name = names.get($id) ?? ""
		match rule {
			Always(_, test) => {
				$always = $always.append({ id: $id, name, test: erased(test) })
			}
			Sometimes(_, test) => {
				$goals = $goals.append({ id: $id, name, test: erased(test) })
			}
			AtRest(_, test) => {
				$rest = $rest.append({ id: $id, name, test: erased(test) })
			}
			AlwaysReachable(_, test) => {
				$reachable = $reachable.append({ id: $id, name, test: erased(test) })
			}
			Eventually(_, target) => {
				$liveness = $liveness.append({ id: $id, name, kind: Eventually(erased(target)) })
			}
			LeadsTo(_, trigger, response) => {
				$liveness = $liveness.append({ id: $id, name, kind: LeadsTo(erased(trigger), erased(response)) })
			}
			WeaklyFair(_, matches) => {
				$weakly_fair = $weakly_fair.append({ id: $id, name, test: erased(matches) })
			}
			StronglyFair(_, matches) => {
				$strongly_fair = $strongly_fair.append({ id: $id, name, test: erased(matches) })
			}
			StepAlways(_, test) => {
				$step_always = $step_always.append({ id: $id, name, test: erased(test) })
			}
			StepSometimes(_, test) => {
				$step_goals = $step_goals.append({ id: $id, name, test: erased(test) })
			}
		}
		$id = $id + 1
	}
	{
		always: $always,
		goals: $goals,
		rest: $rest,
		reachable: $reachable,
		liveness: $liveness,
		weakly_fair: $weakly_fair,
		strongly_fair: $strongly_fair,
		step_always: $step_always,
		step_goals: $step_goals,
	}
}

read_le_u64 : List(U8), U64 -> U64
read_le_u64 = |bytes, offset| {
	var $acc = 0.U64
	for i in 0..<8 {
		b = (bytes.get(offset + i) ?? 0).to_u64()
		$acc = $acc.bitwise_or(b.shl_wrap((i * 8).to_u8_wrap()))
	}
	$acc
}

is_fingerprint128 : [Exact, Fingerprint128(key -> (U64, U64))] -> Bool
is_fingerprint128 = |dedup| match dedup {
	Exact => Bool.False
	Fingerprint128(_) => Bool.True
}

resolve_por : Model.Options(state, event, key), Sorted(state, event) -> PorStatus(event)
resolve_por = |options, rules| match options.independent {
	None => Disabled
	Independent(fn) | ValidateIndependent(fn) => {
		var $reasons = []
		if !rules.step_always.is_empty() or !rules.step_goals.is_empty() {
			$reasons = $reasons.append("step rules (`step_always`/`step_sometimes`)")
		}
		if !rules.reachable.is_empty() or !rules.liveness.is_empty() or !rules.weakly_fair.is_empty() or !rules.strongly_fair.is_empty() {
			$reasons = $reasons.append("temporal/liveness/fairness rules")
		}
		if is_fingerprint128(options.dedup) {
			$reasons = $reasons.append("128-bit fingerprint deduplication (`Fingerprint128`)")
		}
		if $reasons.is_empty() {
			Active(fn)
		} else {
			AutoDisabled($reasons)
		}
	}
}

make_dedup_id : (state -> key), [Exact, Fingerprint128(key -> (U64, U64))], state -> (DedupId(key), Try(key, [NotExact]))
make_dedup_id = |key_fn, dedup, state| {
	k = key_fn(state)
	match dedup {
		Exact => (ExactId(k), Ok(k))
		Fingerprint128(fp) => (FpId(fp(k)), Err(NotExact))
	}
}

empty_seen : [Exact, Fingerprint128(key -> (U64, U64))], Bool -> Seen(state, key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
empty_seen = |dedup, checked| match (dedup, checked) {
	(Exact, Bool.True) => CheckedSeen(Dict.empty())
	(Fingerprint128(_), Bool.True) => CheckedFpSeen(Dict.empty())
	(Exact, Bool.False) => ExactSeen(Set.empty())
	(Fingerprint128(_), Bool.False) => FpSeen(Set.empty())
}

key_collision : Seen(state, key), DedupId(key), state -> Bool
	where [state.is_eq : state, state -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
key_collision = |seen, id_key, after| match (seen, id_key) {
	(CheckedSeen(d), ExactId(k)) => (d.get(k) ?? after) != after
	(CheckedFpSeen(d), FpId(fp)) => (d.get(fp) ?? after) != after
	_ => Bool.False
}

dedup_contains : Seen(state, key), DedupId(key) -> Bool
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
dedup_contains = |seen, id_key| match (seen, id_key) {
	(CheckedSeen(d), ExactId(k)) => d.contains(k)
	(CheckedFpSeen(d), FpId(fp)) => d.contains(fp)
	(ExactSeen(s), ExactId(k)) => s.contains(k)
	(FpSeen(s), FpId(fp)) => s.contains(fp)
	_ => Bool.False
}

dedup_insert : Seen(state, key), DedupId(key), state -> Seen(state, key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
dedup_insert = |seen, id_key, after| match (seen, id_key) {
	(CheckedSeen(d), ExactId(k)) => CheckedSeen(d.insert(k, after))
	(CheckedFpSeen(d), FpId(fp)) => CheckedFpSeen(d.insert(fp, after))
	(ExactSeen(s), ExactId(k)) => ExactSeen(s.insert(k))
	(FpSeen(s), FpId(fp)) => FpSeen(s.insert(fp))
	_ => seen
}

dedup_len : Seen(state, key) -> U64
dedup_len = |seen| match seen {
	CheckedSeen(d) => d.len()
	CheckedFpSeen(d) => d.len()
	ExactSeen(s) => s.len()
	FpSeen(s) => s.len()
}

dedup_id_eq : DedupId(key), DedupId(key) -> Bool
	where [key.is_eq : key, key -> Bool]
dedup_id_eq = |a, b| match (a, b) {
	(ExactId(ka), ExactId(kb)) => ka == kb
	(FpId(fa), FpId(fb)) => fa == fb
	_ => Bool.False
}

empty_index : [Exact, Fingerprint128(key -> (U64, U64))] -> Index(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
empty_index = |dedup| match dedup {
	Exact => ExactIndex(Dict.empty())
	Fingerprint128(_) => FpIndex(Dict.empty())
}

empty_index_like : Index(key) -> Index(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
empty_index_like = |index| match index {
	ExactIndex(_) => ExactIndex(Dict.empty())
	FpIndex(_) => FpIndex(Dict.empty())
}

index_get : Index(key), DedupId(key) -> Try(U64, [KeyNotFound])
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
index_get = |index, id_key| match (index, id_key) {
	(ExactIndex(d), ExactId(k)) => d.get(k)
	(FpIndex(d), FpId(fp)) => d.get(fp)
	_ => Err(KeyNotFound)
}

index_insert : Index(key), DedupId(key), U64 -> Index(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
index_insert = |index, id_key, val| match (index, id_key) {
	(ExactIndex(d), ExactId(k)) => ExactIndex(d.insert(k, val))
	(FpIndex(d), FpId(fp)) => FpIndex(d.insert(fp, val))
	_ => index
}

list_contains : List(item), item -> Bool
	where [item.is_eq : item, item -> Bool]
list_contains = |items, wanted| items.contains(wanted)

## A state a search visited, as an `always_reachable` rule needs it: how it
## was first reached, where its steps lead, whether it was stepped from, and
## which of the rules' targets it satisfies.
Visited(event) : { trace : List(event), next : List(U64), stepped : Bool, meets : List(Bool) }

## For each `always_reachable` rule, in order, a shortest trace to a state
## from which none of its targets can be reached. A state not stepped from
## counts as one that can, so every answer is final. The states are in the
## order the search met them, nearest first, so the first stranded one has
## a shortest trace.
stranded : List(Visited(event)), List(Held(state)) -> List({ rule : Str, trace : List(event) })
stranded = |graph, rules| {
	var $before = graph.map(|_| [])
	var $from = 0
	for visited in graph {
		for to in visited.next {
			$before = $before.set(to, ($before.get(to) ?? []).append($from)) ?? $before
		}
		$from = $from + 1
	}
	var $strands = []
	var $place = 0
	for rule in rules {
		place = $place
		var $can = graph.map(|visited| !visited.stepped or (visited.meets.get(place) ?? Bool.True))
		var $work = []
		var $at = 0
		for can in $can {
			if can {
				$work = $work.append($at)
			}
			$at = $at + 1
		}
		while !$work.is_empty() {
			to = $work.last() ?? 0
			$work = $work.drop_last(1)
			for from in $before.get(to) ?? [] {
				if !($can.get(from) ?? Bool.True) {
					$can = $can.set(from, Bool.True) ?? $can
					$work = $work.append(from)
				}
			}
		}
		match $can.find_first_index(|can| !can) {
			Ok(at) => {
				$strands = $strands.append({ rule: rule.name, trace: graph.get(at).map_ok(|visited| visited.trace) ?? [] })
			}
			Err(_) => {}
		}
		$place = $place + 1
	}
	$strands
}

## A labeled transition in the liveness graph, tagged with which weak and strong
## fairness predicates this event satisfies.
LivenessEdge(event) : {
	event : event,
	to : U64,
	wf_taken : List(U64),
	sf_taken : List(U64),
}

## A state in the liveness graph. `wf_enabled` and `sf_enabled` record which
## fairness predicates are enabled on at least one outgoing transition in the
## full state graph (before filtering by `response`), so enabledness stays exact
## inside any restricted subgraph.
LivenessNode(event) : {
	trace : List(event),
	stepped : Bool,
	edges : List(LivenessEdge(event)),
	wf_enabled : List(U64),
	sf_enabled : List(U64),
	trigger : List(Bool),
	response : List(Bool),
}

make_liveness_node : List(event), List(LivenessRule(state)), state -> LivenessNode(event)
make_liveness_node = |trace, rules, state| {
	var $trigger = []
	var $response = []
	for rule in rules {
		match rule.kind {
			Eventually(target) => {
				$trigger = $trigger.append(Bool.False)
				$response = $response.append(target(state))
			}
			LeadsTo(trig, resp) => {
				$trigger = $trigger.append(trig(state))
				$response = $response.append(resp(state))
			}
		}
	}
	{ trace, stepped: Bool.False, edges: [], wf_enabled: [], sf_enabled: [], trigger: $trigger, response: $response }
}

bs_word_count : U64 -> U64
bs_word_count = |bits| if bits == 0 {
	0
} else {
	(bits + 63) // 64
}

bs_empty : U64 -> List(U64)
bs_empty = |words| List.repeat(0, words)

bs_all : U64 -> List(U64)
bs_all = |bits| {
	words = bs_word_count(bits)
	var $out = []
	for i in 0..<words {
		base = i * 64
		rem = bits - base
		word = if rem >= 64 {
			U64.highest
		} else {
			U64.shl_wrap(1, rem.to_u8_wrap()) - 1
		}
		$out = $out.append(word)
	}
	$out
}

bs_from_tests : List(Held(item)), item -> List(U64)
bs_from_tests = |rules, item| {
	words = bs_word_count(rules.len())
	if words == 0 {
		return []
	}
	var $out = List.repeat(0, words)
	var $bit = 0
	for rule in rules {
		if (rule.test)(item) {
			w_idx = $bit // 64
			mask = U64.shl_wrap(1, ($bit % 64).to_u8_wrap())
			prev = $out.get(w_idx) ?? 0
			$out = $out.set(w_idx, prev.bitwise_or(mask)) ?? $out
		}
		$bit = $bit + 1
	}
	$out
}

bs_or : List(U64), List(U64) -> List(U64)
bs_or = |a, b| {
	var $out = []
	for i in 0..<a.len() {
		$out = $out.append((a.get(i) ?? 0).bitwise_or(b.get(i) ?? 0))
	}
	$out
}

bs_and : List(U64), List(U64) -> List(U64)
bs_and = |a, b| {
	var $out = []
	for i in 0..<a.len() {
		$out = $out.append((a.get(i) ?? 0).bitwise_and(b.get(i) ?? 0))
	}
	$out
}

bs_and_not : List(U64), List(U64) -> List(U64)
bs_and_not = |a, b| {
	var $out = []
	for i in 0..<a.len() {
		bw = b.get(i) ?? 0
		$out = $out.append((a.get(i) ?? 0).bitwise_and(bw.bitwise_xor(U64.highest)))
	}
	$out
}

bs_is_empty : List(U64) -> Bool
bs_is_empty = |a| a.all(|w| w == 0)

bs_intersects : List(U64), List(U64) -> Bool
bs_intersects = |a, b| {
	for i in 0..<a.len() {
		if (a.get(i) ?? 0).bitwise_and(b.get(i) ?? 0) != 0 {
			return Bool.True
		}
	}
	Bool.False
}

SubNode(event) : {
	orig_id : U64,
	edges : List(LivenessEdge(event)),
	wf_enabled : List(U64),
	sf_enabled : List(U64),
}

StemParent(event) : [Root, Via({ from : U64, event : event })]

## Check every liveness rule in declaration order and return a lasso
## counterexample (`stem` + `cycle`) for each one that has a fair violation.
## States that were not stepped from (at the depth limit or state budget of a
## bounded search) are excluded from violating subgraphs so every reported lasso
## is final.
check_liveness : List(LivenessNode(event)), List(LivenessRule(state)), U64, U64 -> List({ rule : Str, stem : List(event), cycle : List(event) })
check_liveness = |nodes, rules, wf_count, sf_count| {
	var $issues = []
	var $place = 0
	for rule in rules {
		is_eventually = match rule.kind {
			Eventually(_) => Bool.True
			LeadsTo(_, _) => Bool.False
		}
		match check_liveness_rule(nodes, rule.name, $place, is_eventually, wf_count, sf_count) {
			Ok(issue) => {
				$issues = $issues.append(issue)
			}
			Err(_) => {}
		}
		$place = $place + 1
	}
	$issues
}

check_liveness_rule : List(LivenessNode(event)), Str, U64, Bool, U64, U64 -> Try({ rule : Str, stem : List(event), cycle : List(event) }, [Holds])
check_liveness_rule = |nodes, rule_name, rule_idx, is_eventually, wf_count, sf_count| {
	n = nodes.len()
	if n == 0 {
		return Err(Holds)
	}
	in_neg_q = nodes.map(|node| node.stepped and !(node.response.get(rule_idx) ?? Bool.False))
	var $triggers = []
	if is_eventually {
		if in_neg_q.get(0) ?? Bool.False {
			$triggers = [0]
		}
	} else {
		for u in 0..<n {
			if in_neg_q.get(u) ?? Bool.False {
				match nodes.get(u) {
					Ok(node) if node.trigger.get(rule_idx) ?? Bool.False => {
						$triggers = $triggers.append(u)
					}
					_ => {}
				}
			}
		}
	}
	if $triggers.is_empty() {
		return Err(Holds)
	}

	# Two-queue shortest-stem BFS inside G_{~Q}. `nodes` is ordered by BFS depth
	# from `init`, so `$triggers` is already sorted by `trace.len()`.
	unreached = U64.highest
	var $stem_len = List.repeat(unreached, n)
	var $parent = List.repeat(Root, n)
	var $t_idx = 0
	var $q = []
	var $q_head = 0

	while $t_idx < $triggers.len() or $q_head < $q.len() {
		t_dist = if $t_idx < $triggers.len() {
			t = $triggers.get($t_idx) ?? 0
			match nodes.get(t) {
				Ok(node) => node.trace.len()
				Err(_) => unreached
			}
		} else {
			unreached
		}
		q_dist = match $q.get($q_head) {
			Ok(item) => item.dist
			Err(_) => unreached
		}
		if t_dist <= q_dist and $t_idx < $triggers.len() {
			t = $triggers.get($t_idx) ?? 0
			$t_idx = $t_idx + 1
			if ($stem_len.get(t) ?? unreached) == unreached {
				$stem_len = $stem_len.set(t, t_dist) ?? $stem_len
				$parent = $parent.set(t, Root) ?? $parent
				match nodes.get(t) {
					Ok(node) => {
						for edge in node.edges {
							if (in_neg_q.get(edge.to) ?? Bool.False) and (($stem_len.get(edge.to) ?? unreached) == unreached) {
								$q = $q.append({ u: edge.to, dist: t_dist + 1, from: t, event: edge.event })
							}
						}
					}
					Err(_) => {}
				}
			}
		} else {
			match $q.get($q_head) {
				Ok(item) => {
					$q_head = $q_head + 1
					if ($stem_len.get(item.u) ?? unreached) == unreached {
						$stem_len = $stem_len.set(item.u, item.dist) ?? $stem_len
						$parent = $parent.set(item.u, Via({ from: item.from, event: item.event })) ?? $parent
						match nodes.get(item.u) {
							Ok(node) => {
								for edge in node.edges {
									if (in_neg_q.get(edge.to) ?? Bool.False) and (($stem_len.get(edge.to) ?? unreached) == unreached) {
										$q = $q.append({ u: edge.to, dist: item.dist + 1, from: item.u, event: edge.event })
									}
								}
							}
							Err(_) => {}
						}
					}
				}
				Err(_) => {
					break
				}
			}
		}
	}

	# Check halted states (no enabled events in the full graph) and build the
	# compact reachable subgraph H <= G_{~Q}.
	var $best_halt_len = unreached
	var $best_halt_u = 0
	var $keep = []
	for u in 0..<n {
		d = $stem_len.get(u) ?? unreached
		if d != unreached {
			$keep = $keep.append(u)
			match nodes.get(u) {
				Ok(node) if node.edges.is_empty() => {
					if d < $best_halt_len {
						$best_halt_len = d
						$best_halt_u = u
					}
				}
				_ => {}
			}
		}
	}

	# Build initial compact subgraph H from `$keep`.
	k = $keep.len()
	var $remap = List.repeat(k, n)
	for local_i in 0..<k {
		orig = $keep.get(local_i) ?? 0
		$remap = $remap.set(orig, local_i) ?? $remap
	}
	var $initial_sub = []
	for orig in $keep {
		match nodes.get(orig) {
			Ok(node) => {
				var $sub_edges = []
				for edge in node.edges {
					mapped = $remap.get(edge.to) ?? k
					if mapped < k {
						$sub_edges = $sub_edges.append({ event: edge.event, to: mapped, wf_taken: edge.wf_taken, sf_taken: edge.sf_taken })
					}
				}
				$initial_sub = $initial_sub.append({
					orig_id: orig,
					edges: $sub_edges,
					wf_enabled: node.wf_enabled,
					sf_enabled: node.sf_enabled,
				})
			}
			Err(_) => {}
		}
	}

	# Emerson-Lei SCC pruning for combined Weak + Strong Fairness.
	all_wf = bs_all(wf_count)
	wf_words = bs_word_count(wf_count)
	sf_words = bs_word_count(sf_count)
	var $worklist = [$initial_sub]
	var $best_scc_len = unreached
	var $best_scc_nodes = []
	var $best_scc_entry = 0

	while !$worklist.is_empty() {
		match $worklist.last() {
			Ok(sub) => {
				$worklist = $worklist.drop_last(1)
				sccs = tarjan_sccs(sub)
				for comp in sccs {
					m = sub.len()
					var $in_comp = List.repeat(Bool.False, m)
					for u in comp {
						$in_comp = $in_comp.set(u, Bool.True) ?? $in_comp
					}
					var $all_wf_en = all_wf
					var $any_wf_taken = bs_empty(wf_words)
					var $any_sf_en = bs_empty(sf_words)
					var $any_sf_taken = bs_empty(sf_words)
					for u in comp {
						match sub.get(u) {
							Ok(node) => {
								if wf_words > 0 {
									$all_wf_en = bs_and($all_wf_en, node.wf_enabled)
								}
								if sf_words > 0 {
									$any_sf_en = bs_or($any_sf_en, node.sf_enabled)
								}
								for edge in node.edges {
									if $in_comp.get(edge.to) ?? Bool.False {
										if wf_words > 0 {
											$any_wf_taken = bs_or($any_wf_taken, edge.wf_taken)
										}
										if sf_words > 0 {
											$any_sf_taken = bs_or($any_sf_taken, edge.sf_taken)
										}
									}
								}
							}
							Err(_) => {}
						}
					}
					violated_wf = bs_and_not($all_wf_en, $any_wf_taken)
					if bs_is_empty(violated_wf) {
						violated_sf = bs_and_not($any_sf_en, $any_sf_taken)
						if bs_is_empty(violated_sf) {
							# Fair non-trivial SCC! Pick the vertex with shortest stem.
							var $entry_local = 0
							var $entry_dist = unreached
							var $idx = 0
							for u in comp {
								match sub.get(u) {
									Ok(node) => {
										d = $stem_len.get(node.orig_id) ?? unreached
										if d < $entry_dist {
											$entry_dist = d
											$entry_local = $idx
										}
									}
									Err(_) => {}
								}
								$idx = $idx + 1
							}
							if $entry_dist < $best_scc_len {
								$best_scc_len = $entry_dist
								$best_scc_nodes = compact_subgraph(sub, comp)
								$best_scc_entry = $entry_local
							}
						} else {
							# Prune every vertex where a violated SF predicate is enabled
							# and re-check the remaining sub-SCCs.
							var $survivors = []
							for u in comp {
								match sub.get(u) {
									Ok(node) => {
										if !bs_intersects(node.sf_enabled, violated_sf) {
											$survivors = $survivors.append(u)
										}
									}
									Err(_) => {}
								}
							}
							if !$survivors.is_empty() {
								$worklist = $worklist.append(compact_subgraph(sub, $survivors))
							}
						}
					}
				}
			}
			Err(_) => {
				break
			}
		}
	}

	if $best_halt_len == unreached and $best_scc_len == unreached {
		return Err(Holds)
	}
	if $best_halt_len <= $best_scc_len {
		stem = reconstruct_stem(nodes, $parent, $best_halt_u)
		Ok({ rule: rule_name, stem, cycle: [] })
	} else {
		entry_orig = match $best_scc_nodes.get($best_scc_entry) {
			Ok(node) => node.orig_id
			Err(_) => 0
		}
		stem = reconstruct_stem(nodes, $parent, entry_orig)
		cycle = build_fair_cycle($best_scc_nodes, $best_scc_entry, wf_count, sf_count)
		Ok({ rule: rule_name, stem, cycle })
	}
}

reconstruct_stem : List(LivenessNode(event)), List(StemParent(event)), U64 -> List(event)
reconstruct_stem = |nodes, parent, target| {
	var $rev = []
	var $cur = target
	while Bool.True {
		match parent.get($cur) {
			Ok(Via({ from, event })) => {
				$rev = $rev.append(event)
				$cur = from
			}
			_ => {
				break
			}
		}
	}
	prefix = match nodes.get($cur) {
		Ok(node) => node.trace
		Err(_) => []
	}
	var $out = prefix
	var $i = $rev.len()
	while $i > 0 {
		$i = $i - 1
		match $rev.get($i) {
			Ok(ev) => {
				$out = $out.append(ev)
			}
			Err(_) => {}
		}
	}
	$out
}

compact_subgraph : List(SubNode(event)), List(U64) -> List(SubNode(event))
compact_subgraph = |sub, keep| {
	m = sub.len()
	k = keep.len()
	var $remap = List.repeat(k, m)
	for local_i in 0..<k {
		u = keep.get(local_i) ?? 0
		$remap = $remap.set(u, local_i) ?? $remap
	}
	var $out = []
	for u in keep {
		match sub.get(u) {
			Ok(node) => {
				var $edges = []
				for edge in node.edges {
					mapped = $remap.get(edge.to) ?? k
					if mapped < k {
						$edges = $edges.append({ ..edge, to: mapped })
					}
				}
				$out = $out.append({ ..node, edges: $edges })
			}
			Err(_) => {}
		}
	}
	$out
}

## Iterative Tarjan's SCC algorithm. Returns all non-trivial strongly connected
## components (those with at least two vertices, or a single vertex with a
## self-loop) in O(|V| + |E|) time without recursion.
tarjan_sccs : List(SubNode(event)) -> List(List(U64))
tarjan_sccs = |nodes| {
	k = nodes.len()
	if k == 0 {
		return []
	}
	var $disc = List.repeat(k, k)
	var $low = List.repeat(k, k)
	var $on_stack = List.repeat(Bool.False, k)
	var $tstack = []
	var $next_disc = 0
	var $sccs = []
	var $frames = []

	for start in 0..<k {
		if ($disc.get(start) ?? k) == k {
			$disc = $disc.set(start, $next_disc) ?? $disc
			$low = $low.set(start, $next_disc) ?? $low
			$next_disc = $next_disc + 1
			$tstack = $tstack.append(start)
			$on_stack = $on_stack.set(start, Bool.True) ?? $on_stack
			$frames = [{ u: start, edge_idx: 0 }]

			while !$frames.is_empty() {
				top_i = $frames.len() - 1
				frame = $frames.get(top_i) ?? { u: 0, edge_idx: 0 }
				u = frame.u
				ei = frame.edge_idx
				edge_count = match nodes.get(u) {
					Ok(node) => node.edges.len()
					Err(_) => 0
				}
				if ei < edge_count {
					$frames = $frames.set(top_i, { u, edge_idx: ei + 1 }) ?? $frames
					v = match nodes.get(u) {
						Ok(node) => match node.edges.get(ei) {
							Ok(edge) => edge.to
							Err(_) => u
						}
						Err(_) => u
					}
					if ($disc.get(v) ?? k) == k {
						$disc = $disc.set(v, $next_disc) ?? $disc
						$low = $low.set(v, $next_disc) ?? $low
						$next_disc = $next_disc + 1
						$tstack = $tstack.append(v)
						$on_stack = $on_stack.set(v, Bool.True) ?? $on_stack
						$frames = $frames.append({ u: v, edge_idx: 0 })
					} else if $on_stack.get(v) ?? Bool.False {
						lu = $low.get(u) ?? k
						dv = $disc.get(v) ?? k
						if dv < lu {
							$low = $low.set(u, dv) ?? $low
						}
					}
				} else {
					$frames = $frames.drop_last(1)
					if !$frames.is_empty() {
						parent_u = ($frames.last() ?? { u: 0, edge_idx: 0 }).u
						lp = $low.get(parent_u) ?? k
						lu = $low.get(u) ?? k
						if lu < lp {
							$low = $low.set(parent_u, lu) ?? $low
						}
					}
					if ($low.get(u) ?? k) == ($disc.get(u) ?? k) {
						var $comp = []
						while !$tstack.is_empty() {
							w = $tstack.last() ?? 0
							$tstack = $tstack.drop_last(1)
							$on_stack = $on_stack.set(w, Bool.False) ?? $on_stack
							$comp = $comp.append(w)
							if w == u {
								break
							}
						}
						has_self_loop = if $comp.len() == 1 {
							match nodes.get(u) {
								Ok(node) => node.edges.any(|e| e.to == u)
								Err(_) => Bool.False
							}
						} else {
							Bool.False
						}
						if $comp.len() > 1 or has_self_loop {
							$sccs = $sccs.append($comp)
						}
					}
				}
			}
		}
	}
	$sccs
}

EdgeStep(event) : { from : U64, edge : LivenessEdge(event) }

build_fair_cycle : List(SubNode(event)), U64, U64, U64 -> List(event)
build_fair_cycle = |scc, entry_idx, wf_count, sf_count| {
	wf_words = bs_word_count(wf_count)
	sf_words = bs_word_count(sf_count)
	var $wf_need = match scc.get(entry_idx) {
		Ok(node) => if wf_words > 0 {
			node.wf_enabled
		} else {
			[]
		}
		Err(_) => bs_empty(wf_words)
	}
	var $sf_need = bs_empty(sf_words)
	if sf_words > 0 {
		for node in scc {
			$sf_need = bs_or($sf_need, node.sf_enabled)
		}
	}
	var $cur = entry_idx
	var $cycle = []

	while !bs_is_empty($wf_need) or !bs_is_empty($sf_need) {
		segment = find_nearest_obligation(scc, $cur, $wf_need, $sf_need)
		if segment.is_empty() {
			break
		}
		for edge in segment {
			$cycle = $cycle.append(edge.event)
			if wf_words > 0 {
				$wf_need = bs_and_not($wf_need, edge.wf_taken)
				match scc.get(edge.to) {
					Ok(dst) => {
						$wf_need = bs_and($wf_need, dst.wf_enabled)
					}
					Err(_) => {}
				}
			}
			if sf_words > 0 {
				$sf_need = bs_and_not($sf_need, edge.sf_taken)
			}
			$cur = edge.to
		}
	}

	if $cycle.is_empty() {
		shortest_nonempty_cycle(scc, entry_idx)
	} else if $cur != entry_idx {
		$cycle.concat(shortest_path_events(scc, $cur, entry_idx))
	} else {
		$cycle
	}
}

find_nearest_obligation : List(SubNode(event)), U64, List(U64), List(U64) -> List(LivenessEdge(event))
find_nearest_obligation = |scc, start, wf_need, sf_need| {
	m = scc.len()
	var $seen = List.repeat(Bool.False, m)
	$seen = $seen.set(start, Bool.True) ?? $seen
	var $pred = List.repeat(None, m)
	var $q = [start]
	var $head = 0

	while $head < $q.len() {
		u = $q.get($head) ?? 0
		$head = $head + 1
		match scc.get(u) {
			Ok(node) => {
				for edge in node.edges {
					edge_helps = bs_intersects(wf_need, edge.wf_taken) or bs_intersects(sf_need, edge.sf_taken)
					dest_helps = match scc.get(edge.to) {
						Ok(dst) => !bs_is_empty(bs_and_not(wf_need, dst.wf_enabled))
						Err(_) => Bool.False
					}
					if edge_helps or dest_helps {
						return unwind_edges($pred, u).append(edge)
					}
					if !($seen.get(edge.to) ?? Bool.True) {
						$seen = $seen.set(edge.to, Bool.True) ?? $seen
						$pred = $pred.set(edge.to, Some({ from: u, edge })) ?? $pred
						$q = $q.append(edge.to)
					}
				}
			}
			Err(_) => {}
		}
	}
	[]
}

shortest_nonempty_cycle : List(SubNode(event)), U64 -> List(event)
shortest_nonempty_cycle = |scc, start| {
	m = scc.len()
	var $seen = List.repeat(Bool.False, m)
	var $pred = List.repeat(None, m)
	var $q = []
	match scc.get(start) {
		Ok(node) => {
			for edge in node.edges {
				if edge.to == start {
					return [edge.event]
				}
				if !($seen.get(edge.to) ?? Bool.True) {
					$seen = $seen.set(edge.to, Bool.True) ?? $seen
					$pred = $pred.set(edge.to, Some({ from: start, edge })) ?? $pred
					$q = $q.append(edge.to)
				}
			}
		}
		Err(_) => {}
	}
	var $head = 0
	while $head < $q.len() {
		u = $q.get($head) ?? 0
		$head = $head + 1
		match scc.get(u) {
			Ok(node) => {
				for edge in node.edges {
					if edge.to == start {
						return unwind_edges($pred, u).append(edge).map(|e| e.event)
					}
					if !($seen.get(edge.to) ?? Bool.True) {
						$seen = $seen.set(edge.to, Bool.True) ?? $seen
						$pred = $pred.set(edge.to, Some({ from: u, edge })) ?? $pred
						$q = $q.append(edge.to)
					}
				}
			}
			Err(_) => {}
		}
	}
	[]
}

shortest_path_events : List(SubNode(event)), U64, U64 -> List(event)
shortest_path_events = |scc, start, goal| {
	if start == goal {
		return []
	}
	m = scc.len()
	var $seen = List.repeat(Bool.False, m)
	$seen = $seen.set(start, Bool.True) ?? $seen
	var $pred = List.repeat(None, m)
	var $q = [start]
	var $head = 0
	while $head < $q.len() {
		u = $q.get($head) ?? 0
		$head = $head + 1
		match scc.get(u) {
			Ok(node) => {
				for edge in node.edges {
					if edge.to == goal {
						return unwind_edges($pred, u).append(edge).map(|e| e.event)
					}
					if !($seen.get(edge.to) ?? Bool.True) {
						$seen = $seen.set(edge.to, Bool.True) ?? $seen
						$pred = $pred.set(edge.to, Some({ from: u, edge })) ?? $pred
						$q = $q.append(edge.to)
					}
				}
			}
			Err(_) => {}
		}
	}
	[]
}

unwind_edges : List([None, Some(EdgeStep(event))]), U64 -> List(LivenessEdge(event))
unwind_edges = |pred, target| {
	var $rev = []
	var $cur = target
	while Bool.True {
		match pred.get($cur) {
			Ok(Some({ from, edge })) => {
				$rev = $rev.append(edge)
				$cur = from
			}
			_ => {
				break
			}
		}
	}
	var $out = []
	var $i = $rev.len()
	while $i > 0 {
		$i = $i - 1
		match $rev.get($i) {
			Ok(ev) => {
				$out = $out.append(ev)
			}
			Err(_) => {}
		}
	}
	$out
}

## The first of these rules that this state, or this step, fails.
first_broken : List(Held(subject)), subject -> [Fine, Broken(Str)]
first_broken = |rules, subject| {
	for rule in rules {
		if !(rule.test)(subject) {
			return Broken(rule.name)
		}
	}
	Fine
}

## Every one of these rules that this state, or this step, fails.
every_broken : List(Held(subject)), subject -> List(Str)
every_broken = |rules, subject| {
	var $broken = []
	for rule in rules {
		if !(rule.test)(subject) {
			$broken = $broken.append(rule.name)
		}
	}
	$broken
}

## What the verdict of a report means, without the notes `explain` adds.
explain_verdict : Model.Report(event) -> Str
explain_verdict = |report| {
	states = report.states.to_str()
	depth = report.depth.to_str()
	steps = report.steps.to_str()
	total = (report.reached.len() + report.unreached.len()).to_str()
	missed = "${report.unreached.len().to_str()} of ${total}"
	exhausted = "The search ran out of new states: ${states} visited, the farthest ${depth} events from the start, with ${steps} steps checked."
	bounded = "The depth limit stopped the search: ${states} states visited, ${steps} steps checked, and the frontier left unexpanded."
	bounded_states = "The state budget stopped the search: ${states} states visited, ${steps} steps checked, and depth ${depth} incomplete."
	stopped = "The search stopped there (states visited: ${states}, steps checked: ${steps})."
	match report.verdict {
		KeyCollision({ trace }) => "Invalid reduction. Different states share a key after ${trace.len().to_str()} events. Use full-state keys."
		Holds(Conditional) => "No failure in the reduced search of ${states} states. Validate the reduction against an exact search."
		Unreached({ extent: Conditional, .. }) => "Goals missed in the reduced search: ${quoted(report.unreached)}. Check reachability with an exact search."
		Vacuous({ reason: NoStep }) => "Vacuous: no event is enabled in `init`, so no step was taken and nothing was tested. Check `init` and `enabled`."
		Vacuous({ reason: NeverTriggered(rules) }) => "Vacuous: no reachable state meets the trigger of ${quoted(rules)}, so nothing had to follow. Correct the trigger, or make the machine reach it. ${exhausted}"
		Holds(Exhausted) => "Holds for every reachable state. ${exhausted} Goals reached: ${total} of ${total}."
		Holds(Bounded) => match report.bounded_reason {
			States => "Holds up to ${states} states visited (depth ${depth} incomplete), and nothing is known beyond that. ${bounded_states} Goals reached: ${total} of ${total}."
			_ => "Holds within ${depth} events of the start, and nothing is known beyond that. ${bounded} Goals reached: ${total} of ${total}."
		}
		Unreached({ rule: _, extent: Exhausted }) => "No rule fails in any reachable state, and ${missed} goals can never be reached: ${quoted(report.unreached)}. ${exhausted}"
		Unreached({ rule: _, extent: Bounded }) => match report.bounded_reason {
			States => "No rule fails in ${states} states visited (depth ${depth} incomplete), and ${missed} goals were not reached there: ${quoted(report.unreached)}. They may be reachable further on. ${bounded_states}"
			_ => "No rule fails within ${depth} events of the start, and ${missed} goals were not reached there: ${quoted(report.unreached)}. They may be reachable further on. ${bounded}"
		}
		Violated({ rule, trace }) => "Violated: \"${rule}\" fails at the end of a trace of length ${trace.len().to_str()}, and no shorter trace breaks an `always` rule. Rules broken there: ${quoted(report.blamed)}. ${stopped}"
		Deadlock({ rule, trace }) => "Deadlock: a trace of length ${trace.len().to_str()} leaves the machine at rest where \"${rule}\" forbids it, and no shorter trace breaks any rule. ${stopped}"
		Stranded({ rule, trace }) => "Stranded: a trace of length ${trace.len().to_str()} leads to a state from which \"${rule}\" can never be met, and no shorter trace leads to such a state. Every state reachable from there was visited, and no `always` rule fails (states visited: ${states}, steps checked: ${steps})."
		Unfulfilled({ rule, stem, cycle }) => if cycle.is_empty() {
			"Unfulfilled: a trace of length ${stem.len().to_str()} halts without fulfilling \"${rule}\". Every state along it was visited, and no `always` rule fails (states visited: ${states}, steps checked: ${steps})."
		} else {
			"Unfulfilled: a fair run follows a stem of length ${stem.len().to_str()} and repeats a cycle of length ${cycle.len().to_str()} without fulfilling \"${rule}\". Every state in the cycle was visited, and no `always` rule fails (states visited: ${states}, steps checked: ${steps})."
		}
		PorUnsound({ kind, trace, first: _, second: _ }) => {
			reason = match kind {
				KeyCollision => "cannot be validated with a key that merges distinct states"
				Reflexive => "marked an enabled event independent of itself"
				Asymmetric => "gave asymmetric answers for an enabled event pair"
				DisablesPeer => "marked an enabled pair independent even though one disables the other"
				NonCommuting => "marked an enabled pair independent even though the resulting states or keys do not commute"
			}
			"PorUnsound: the `independent` predicate ${reason} after a trace of length ${trace.len().to_str()}. ${stopped}"
		}
	}
}

## Rule names as they read in a sentence: quoted, with commas between.
quoted : List(Str) -> Str
quoted = |rules| Str.join_with(rules.map(|rule| "\"${rule}\""), ", ")

## The names of these goals, about states and about steps, in the order
## their rules were written. Each list is already in that order, so this
## merges the two by their places in the machine's list.
waiting : List(Held(state)), List(Held(step)) -> List(Str)
waiting = |state_goals, step_goals| {
	var $names = []
	var $state_at = 0
	var $step_at = 0
	while $state_at < state_goals.len() or $step_at < step_goals.len() {
		match (state_goals.get($state_at), step_goals.get($step_at)) {
			(Ok(about_state), Ok(about_step)) if about_state.id > about_step.id => {
				$names = $names.append(about_step.name)
				$step_at = $step_at + 1
			}
			(Ok(about_state), _) => {
				$names = $names.append(about_state.name)
				$state_at = $state_at + 1
			}
			(Err(_), Ok(about_step)) => {
				$names = $names.append(about_step.name)
				$step_at = $step_at + 1
			}
			(Err(_), Err(_)) => {
				break
			}
		}
	}
	$names
}

## The goals met, in the order their rules were written.
witnesses : List({ id : U64, rule : Str, trace : List(event) }), U64 -> List({ rule : Str, trace : List(event) })
witnesses = |found, count| {
	var $met = []
	for id in 0..<count {
		match found.find_first(|met| met.id == id) {
			Ok(met) => {
				$met = $met.append({ rule: met.rule, trace: met.trace })
			}
			Err(_) => {}
		}
	}
	$met
}

## Add the goals this state, or this step, meets to the names already
## reached. One plain loop: the list functions here cost a fuzz target many
## times as long to compile, and bought no speed.
reached : List(Held(subject)), subject, List(Str) -> List(Str)
reached = |wanted_goals, subject, seen| {
	var $seen = seen
	for wanted in wanted_goals {
		if !$seen.contains(wanted.name) and (wanted.test)(subject) {
			$seen = $seen.append(wanted.name)
		}
	}
	$seen
}

## Is this state at rest: can nothing happen, or nothing that changes it?
resting : Model.Machine(state, event), state -> Bool
	where [state.is_eq : state, state -> Bool]
resting = |machine, state| (machine.enabled)(state).all(|event| (machine.step)(state, event) == state)

## How many of the enabled events one byte can choose among. Every list of
## bytes is a path already, so no list is left to mean a choice beyond these.
byte_choices = 256.U64

## The path behind `walk`: each byte chooses among the enabled events.
walk_path : Model.Machine(state, event), List(U8) -> Path(state, event)
	where [state.is_eq : state, state -> Bool]
walk_path = |machine, bytes| drive(
	machine,
	bytes,
	|state, byte, _| {
		options = (machine.enabled)(state)
		count = options.len()
		if count == 0 {
			Stop
		} else {
			match options.get(byte.to_u64() % count) {
				Ok(event) => Take({ event, listed: Bool.True, among: count })
				Err(_) => Stop
			}
		}
	},
)

## The bytes that make `walk` take exactly this trace, or the index of the
## first event that is not enabled, or that is listed beyond a byte's choices.
walk_bytes : Model.Machine(state, event), List(event) -> Try(List(U8), [Disabled({ at : U64 }), BeyondByte({ at : U64 })])
	where [event.is_eq : event, event -> Bool]
walk_bytes = |machine, trace| {
	var $state = machine.init
	var $bytes = []
	for event in trace {
		match position((machine.enabled)($state), event) {
			Ok(index) if index < byte_choices => {
				$bytes = $bytes.append(index.to_u8_wrap())
			}
			Ok(_) => {
				return Err(BeyondByte({ at: $bytes.len() }))
			}
			Err(_) => {
				return Err(Disabled({ at: $bytes.len() }))
			}
		}
		$state = (machine.step)($state, event)
	}
	Ok($bytes)
}

position : List(item), item -> Try(U64, [NotFound])
	where [item.is_eq : item, item -> Bool]
position = |items, wanted| {
	var $index = 0
	for item in items {
		if item == wanted {
			return Ok($index)
		}
		$index = $index + 1
	}
	Err(NotFound)
}

## What `drive` found along one path. `refused` is the index of a choice that
## `choose` would not take, which ends the path. `widest` is the most events
## that one choice was among, where `choose` says so.
Path(state, event) : {
	trace : List(event),
	state : state,
	reached : List(Str),
	disabled : List(U64),
	verdict : [Completed, Violated({ rule : Str }), Deadlock({ rule : Str })],
	refused : [Nothing, At(U64)],
	widest : U64,
}

## A path as `walk` and `replay` report it.
strict : Path(state, event) -> Model.Run(state, event)
strict = |path| {
	trace: path.trace,
	state: path.state,
	reached: path.reached,
	verdict: match path.refused {
		At(at) => Disabled({ at: at })
		Nothing => match path.verdict {
			Completed => Completed
			Violated(found) => Violated(found)
			Deadlock(found) => Deadlock(found)
		}
	},
}

## The loop behind `walk`, `replay`, `apply` and the fuzz targets. `choose`
## turns the state and the next choice into the event to take, and says
## whether that event was among the enabled ones. It asks `enabled` only if
## it needs to, so a path that is applied as it comes costs nothing there.
drive : Model.Machine(state, event), List(choice), (state, choice, U64 -> [Take({ event : event, listed : Bool, among : U64 }), Stop, Refuse(U64)]) -> Path(state, event)
	where [state.is_eq : state, state -> Bool]
drive = |machine, choices, choose| {
	rules = sorted(machine.rules)
	var $state = machine.init
	var $trace = []
	var $widest = 0.U64
	var $disabled = []
	var $reached = reached(rules.goals, $state, [])
	match first_broken(rules.always, $state) {
		Broken(rule) => {
			return { trace: $trace, state: $state, reached: $reached, disabled: $disabled, verdict: Violated({ rule: rule }), refused: Nothing, widest: $widest }
		}
		Fine => {}
	}
	if !rules.rest.is_empty() and resting(machine, $state) {
		match first_broken(rules.rest, $state) {
			Broken(rule) => {
				return { trace: $trace, state: $state, reached: $reached, disabled: $disabled, verdict: Deadlock({ rule: rule }), refused: Nothing, widest: $widest }
			}
			Fine => {}
		}
	}
	for choice in choices {
		match choose($state, choice, $trace.len()) {
			Take({ event, listed, among }) => {
				$widest = U64.max($widest, among)
				if !listed {
					$disabled = $disabled.append($trace.len())
				}
				step = { before: $state, event, after: (machine.step)($state, event) }
				$state = step.after
				$trace = $trace.append(event)
				state_broken = first_broken(rules.always, $state)
				either_broken = match state_broken {
					Fine => first_broken(rules.step_always, step)
					Broken(rule) => Broken(rule)
				}
				match either_broken {
					Broken(rule) => {
						return { trace: $trace, state: $state, reached: $reached, disabled: $disabled, verdict: Violated({ rule: rule }), refused: Nothing, widest: $widest }
					}
					Fine => {}
				}
				$reached = reached(rules.step_goals, step, reached(rules.goals, $state, $reached))
				if !rules.rest.is_empty() and resting(machine, $state) {
					match first_broken(rules.rest, $state) {
						Broken(rule) => {
							return { trace: $trace, state: $state, reached: $reached, disabled: $disabled, verdict: Deadlock({ rule: rule }), refused: Nothing, widest: $widest }
						}
						Fine => {}
					}
				}
			}
			Refuse(at) => {
				return { trace: $trace, state: $state, reached: $reached, disabled: $disabled, verdict: Completed, refused: At(at), widest: $widest }
			}
			Stop => {
				break
			}
		}
	}

	{ trace: $trace, state: $state, reached: $reached, disabled: $disabled, verdict: Completed, refused: Nothing, widest: $widest }
}

## How a recording gets the header it lacks.
header_advice : Str
header_advice = "`TARGET validate` writes that when it saves a recording, from the `trace_integrity` view of the database it reads, so save the recording again with it"

## A recording's verdict, with the events the machine was given and the
## number of records the header counts, which a report quotes beside it.
## This is all of [`check_recording`](#Model.check_recording), and a
## `trace_target` reports what it returns, so the two cannot disagree.
lift_observed_rule : Model.Rule(state, action, Bool) -> Model.Rule(state, Model.ObservedEvent(action, output), Bool)
lift_observed_rule = |rule| match rule {
	Always(name, fn) => Always(name, fn)
	Sometimes(name, fn) => Sometimes(name, fn)
	AtRest(name, fn) => AtRest(name, fn)
	AlwaysReachable(name, fn) => AlwaysReachable(name, fn)
	Eventually(name, fn) => Eventually(name, fn)
	LeadsTo(name, p, q) => LeadsTo(name, p, q)
	WeaklyFair(name, fn) => WeaklyFair(name, |ev| fn(ev.action))
	StronglyFair(name, fn) => StronglyFair(name, |ev| fn(ev.action))
	StepAlways(name, fn) => StepAlways(name, |{ before, event, after }| fn({ before, event: event.action, after }))
	StepSometimes(name, fn) => StepSometimes(name, |{ before, event, after }| fn({ before, event: event.action, after }))
}

lift_ref_rule : Model.Rule(ref, event, Bool) -> Model.Rule(Model.RefState(sut, ref), event, Bool)
lift_ref_rule = |rule| match rule {
	Always(name, fn) => Always(name, |RefState.(s)| fn(s.ref))
	Sometimes(name, fn) => Sometimes(name, |RefState.(s)| fn(s.ref))
	AtRest(name, fn) => AtRest(name, |RefState.(s)| fn(s.ref))
	AlwaysReachable(name, fn) => AlwaysReachable(name, |RefState.(s)| fn(s.ref))
	Eventually(name, fn) => Eventually(name, |RefState.(s)| fn(s.ref))
	LeadsTo(name, p, q) => LeadsTo(name, |RefState.(s)| p(s.ref), |RefState.(s)| q(s.ref))
	WeaklyFair(name, fn) => WeaklyFair(name, fn)
	StronglyFair(name, fn) => StronglyFair(name, fn)
	StepAlways(name, fn) => StepAlways(name, |{ before: RefState.(b), event, after: RefState.(a) }| fn({ before: b.ref, event, after: a.ref }))
	StepSometimes(name, fn) => StepSometimes(name, |{ before: RefState.(b), event, after: RefState.(a) }| fn({ before: b.ref, event, after: a.ref }))
}

## What a target found in a recording. `explained` says what the search for
## hidden steps added: nothing, when the target names none or the recording
## never reached the machine.
Recorded(state, event) : {
	verdict : Model.TraceVerdict(state, event),
	events : List(event),
	records : Try(U64, [Null]),
	snapshot_mode : Bool,
	explained : [Nothing, Needed({ steps : U64, states : U64, without : Str }), Tried(U64), Unsettled(Str)],
}

recorded : Model.TraceTarget(state, event, row), List(U8) -> Recorded(state, event)
	where [row.Model.Columns]
recorded = |config, bytes| {
	is_snapshot = match config.snapshot_sync {
		FromInit => Bool.False
		FromSnapshot(_) => Bool.True
	}
	unreadable = |problem| { verdict: Unreadable(problem), events: [], records: Err(Null), snapshot_mode: is_snapshot, explained: Nothing }
	if bytes.is_empty() {
		return unreadable("the recording does not state its integrity: the file is empty. ${header_advice}")
	}
	# `Recording` is the one place that knows how a recording is held as
	# bytes. It reads lines of JSON for now, and says there why and what a
	# sequence of CBOR items would carry better.
	match Recording.stated(bytes) {
		Err(NoHeader) => unreadable("the recording does not state its integrity: it does not begin with a recording's header. ${header_advice}")
		Err(NoRowCount) => unreadable("the recording does not count its rows, so nothing says whether a row was removed from the file after it was saved. `TARGET validate` writes the count, so save the recording again with it")
		Ok(stated) => {
			match header_refusal(stated, config.needs) {
				Err(verdict) => {
					return { verdict, events: [], records: stated.records, snapshot_mode: is_snapshot, explained: Nothing }
				}
				Ok({}) => {}
			}
			match Recording.rows(bytes, stated.rows_at) {
				Err(problem) => unreadable(problem)
				Ok(rows) => {
					held = rows.len()
					if stated.rows != held {
						return unreadable("the recording counts ${rows_of(stated.rows)} and holds ${held.to_str()}, so the file was cut or changed after it was saved")
					}
					if held == 0 {
						return unreadable("the recording holds no rows, so the query selected nothing for the machine to check")
					}
					decode = config.decode
					match config.snapshot_sync {
						FromInit => match decode({ meta: stated.meta, rows }) {
							Err(reason) => unreadable(reason)
							Ok([]) => unreadable("`decode` made no events of ${rows_of(held)}, and a run with no events breaks no rule")
							Ok(events) => {
								judged(config, config.machine.init, events, { records: stated.records, snapshot_mode: Bool.False })
							}
						}
						FromSnapshot(sync_fn) => {
							if held < 2 {
								return unreadable("snapshot trace requires at least 2 rows (row 1 snapshot plus at least 1 event row)")
							}
							row0 = match rows.get(0) {
								Ok(r) => r
								Err(_) => return unreadable("snapshot trace is missing row 1")
							}
							start_state = match sync_fn(row0) {
								Ok(s) => s
								Err(msg) => return unreadable("snapshot sync failed: ${msg}")
							}
							match decode({ meta: stated.meta, rows: rows.drop_first(1) }) {
								Err(reason) => unreadable(reason)
								Ok([]) => unreadable("`decode` made no events from the rows after the snapshot, and a run with no events breaks no rule")
								Ok(events) => {
									judged(config, start_state, events, { records: stated.records, snapshot_mode: Bool.True })
								}
							}
						}
					}
				}
			}
		}
	}
}

judged : Model.TraceTarget(state, event, row), state, List(event), { records : Try(U64, [Null]), snapshot_mode : Bool } -> Recorded(state, event)
judged = |config, start, events, { records, snapshot_mode }| {
	count = events.len()
	answer = |verdict, explained| { verdict, events, records, snapshot_mode, explained }
	match config.hidden {
		AllRecorded => answer(Model.check_trace_from(config.machine, start, { allows: config.allows, finished: config.finished }, events), Nothing)
		_ => match explain_hidden(config.machine, start, { allows: config.allows, finished: config.finished, hidden: config.hidden }, events) {
			Explained({ hidden_steps, states, state, reached: met, unreached, without }) => answer(
				Accepted({ state, reached: met, unreached }),
				Needed({ steps: hidden_steps, states, without: if (without.is_accepted()) "" else trace_rejection(without, { events: count, records }) }),
			)
			Refuted({ verdict, states }) => answer(verdict, Tried(states))
			Undecided({ at, limit }) => {
				place = if (at == count) "after the last of ${counted_events(count)}" else "before event ${at.to_str()} of ${counted_events(count)}"
				why = match limit {
					MaxStates(most) => "${place} the run may be in more than ${most.to_str()} states. List fewer hidden events, or raise `max_states`"
					MaxSteps(most) => "${place} more than ${most.to_str()} hidden steps still lead to new states. List fewer hidden events, or raise `max_steps`"
				}
				answer(Unreadable(why), Unsettled(why))
			}
		}
	}
}

## The most explanations of a run kept apart are one for each state it may be
## in: how it got there matters only for the number of hidden steps and the
## goals.
explain_hidden : Model.Machine(state, event), state, { allows : state, event -> Try({}, Str), finished : state -> Bool, hidden : Model.Hidden(state, event) }, List(event) -> Model.HiddenVerdict(state, event)
explain_hidden = |machine, start, { allows, finished, hidden }, events| {
	rules = sorted(machine.rules)
	# The recorded events alone, first: a recording that needs no hidden step
	# is accepted as it is without them.
	without = Model.check_trace_from(machine, start, { allows, finished }, events)
	search = match (hidden, without) {
		(_, Accepted({ state, reached: met, unreached })) => {
			return Explained({ hidden_steps: 0, states: 1, state, reached: met, unreached, without })
		}
		(_, ViolatedAtStart(_)) | (AllRecorded, _) => {
			return Refuted({ verdict: without, states: 1 })
		}
		(Hidden(limits), _) => limits
	}
	improve = search.improve
	var $possible = [{ state: start, hidden: 0, reached: reached(rules.goals, start, []) }]
	var $most = 1.U64
	var $at = 0.U64
	for event in events {
		open = match reach_hidden(machine, rules, search, $possible) {
			Err(limit) => {
				return Undecided({ at: $at, limit })
			}
			Ok(found) => found
		}
		$most = U64.max($most, open.len())
		var $next = []
		var $failed = []
		for from in open {
			match allows(from.state, event) {
				Err(why) => {
					$failed = $failed.append({ hidden: from.hidden, verdict: Refused({ at: $at, event, state: from.state, why }) })
				}
				Ok(_) => match rule_step(machine, rules, from, event) {
					Err({ rule, after }) => {
						$failed = $failed.append({ hidden: from.hidden, verdict: Violated({ rule, at: $at, event, before: from.state, after }) })
					}
					Ok(entry) => {
						$next = $next.append(entry)
					}
				}
			}
		}
		if $next.is_empty() {
			return Refuted({ verdict: fewest_hidden($failed, without), states: open.len() })
		}
		$possible = improve([], $next, search.max_states).known
		$at = $at + 1
	}
	open = match reach_hidden(machine, rules, search, $possible) {
		Err(limit) => {
			return Undecided({ at: $at, limit })
		}
		Ok(found) => found
	}
	ended = open.keep_if(|one| finished(one.state))
	least = ended.fold(U64.highest, |so_far, one| U64.min(so_far, one.hidden))
	match ended.keep_if(|one| one.hidden == least) {
		[] => Refuted({ verdict: fewest_hidden(open.map(|one| { hidden: one.hidden, verdict: Unfinished({ state: one.state }) }), without), states: open.len() })
		[first, .. as others] => {
			met = others.fold(first.reached, |so_far, one| so_far.keep_if(|name| one.reached.contains(name)))
			goals_in_order = waiting(rules.goals, rules.step_goals)
			Explained({
				hidden_steps: least,
				states: U64.max($most, open.len()),
				state: first.state,
				reached: goals_in_order.keep_if(|name| met.contains(name)),
				unreached: goals_in_order.drop_if(|name| met.contains(name)),
				without,
			})
		}
	}
}

## Every state that hidden steps can lead to, the given ones included.
reach_hidden : Model.Machine(state, event), Sorted(state, event), { events : state -> List(event), max_states : U64, max_steps : U64, improve : List(Model.PossibleState(state)), List(Model.PossibleState(state)), U64 -> { known : List(Model.PossibleState(state)), changed : List(Model.PossibleState(state)), full : Bool } }, List(Model.PossibleState(state)) -> Try(List(Model.PossibleState(state)), [MaxStates(U64), MaxSteps(U64)])
reach_hidden = |machine, rules, { events, max_states, max_steps, improve }, start| {
	var $known = start
	var $changed = start
	var $steps = 0.U64
	if start.len() > max_states {
		return Err(MaxStates(max_states))
	}
	while !$changed.is_empty() {
		var $found = []
		for from in $changed {
			for event in events(from.state) {
				match rule_step(machine, rules, from, event) {
					# The run did not go this way, or it broke the rule unseen.
					Err(_) => {}
					Ok(entry) => {
						$found = $found.append({ ..entry, hidden: entry.hidden + 1 })
					}
				}
			}
		}
		better = improve($known, $found, max_states)
		if better.full {
			return Err(MaxStates(max_states))
		}
		if !better.changed.is_empty() and $steps == max_steps {
			return Err(MaxSteps(max_steps))
		}
		$known = better.known
		$changed = better.changed
		$steps = $steps + 1
	}
	Ok($known)
}

## Take one step, unless it breaks a rule.
rule_step : Model.Machine(state, event), Sorted(state, event), Model.PossibleState(state), event -> Try(Model.PossibleState(state), { rule : Str, after : state })
rule_step = |machine, rules, from, event| {
	step = { before: from.state, event, after: (machine.step)(from.state, event) }
	broken = match first_broken(rules.always, step.after) {
		Fine => first_broken(rules.step_always, step)
		Broken(rule) => Broken(rule)
	}
	match broken {
		Broken(rule) => Err({ rule, after: step.after })
		Fine => Ok({ state: step.after, hidden: from.hidden, reached: reached(rules.step_goals, step, reached(rules.goals, step.after, from.reached)) })
	}
}

## The failure to show of several: the one that supposes the least.
fewest_hidden : List({ hidden : U64, verdict : Model.TraceVerdict(state, event) }), Model.TraceVerdict(state, event) -> Model.TraceVerdict(state, event)
fewest_hidden = |failures, otherwise| {
	var $least = U64.highest
	var $verdict = otherwise
	for failure in failures {
		if failure.hidden < $least {
			$least = failure.hidden
			$verdict = failure.verdict
		}
	}
	$verdict
}

## Add states to those known. A state found again keeps its fewest hidden
## steps, and of its goals those that every way with so few reaches. `changed`
## holds the states that are new or better.
improve_possible : List(Model.PossibleState(state)), List(Model.PossibleState(state)), U64 -> { known : List(Model.PossibleState(state)), changed : List(Model.PossibleState(state)), full : Bool }
	where [state.is_eq : state, state -> Bool, state.to_hash : state, Hasher -> Hasher]
improve_possible = |before, found, max_states| {
	var $known = before
	var $places = Dict.empty()
	var $index = 0.U64
	for one in before {
		$places = $places.insert(one.state, $index)
		$index = $index + 1
	}
	var $changed = []
	for one in found {
		match $places.get(one.state) {
			Err(_) => {
				$places = $places.insert(one.state, $known.len())
				$known = $known.append(one)
				$changed = $changed.append(one)
				if $known.len() > max_states {
					return { known: $known, changed: $changed, full: Bool.True }
				}
			}
			Ok(place) => {
				old = $known.get(place) ?? one
				shared = old.reached.keep_if(|name| one.reached.contains(name))
				better = if (one.hidden < old.hidden) one else if (one.hidden == old.hidden) { ..old, reached: shared } else old
				if better.hidden < old.hidden or better.reached.len() < old.reached.len() {
					$known = $known.set(place, better) ?? $known
					$changed = $changed.append(better)
				}
			}
		}
	}
	{ known: $known, changed: $changed, full: Bool.False }
}

## Tell the runner how a recording was accepted, or why it was not decided.
## `validate` prints it.
trace_facts! : Recorded(state, event) => {}
trace_facts! = |{ snapshot_mode, explained, .. }| {
	hidden = match explained {
		Needed({ steps, states, without }) => [("hidden_steps", Telemetry.unsigned(steps)), ("possible_states", Telemetry.unsigned(states)), ("without_hidden", Telemetry.string(without))]
		Unsettled(why) => [("undecided", Telemetry.string("recording inconclusive: ${why}"))]
		_ => []
	}
	if snapshot_mode or !hidden.is_empty() {
		Telemetry.row!(30, [("from_snapshot", Telemetry.boolean(snapshot_mode))].concat(hidden))
	}
}

rejection_text : Model.TraceVerdict(state, event), Recorded(state, event) -> Str
rejection_text = |verdict, found| {
	line = trace_rejection(verdict, { events: found.events.len(), records: found.records })
	match found.explained {
		Tried(states) => "${line}; no hidden step explains the recording: ${if (states == 1) "the run could only be in this state" else "it fails from each of the ${states.to_str()} states the run may be in here"}"
		Unsettled(why) => "recording inconclusive: ${why}"
		_ => line
	}
}

counted_events : U64 -> Str
counted_events = |count| if (count == 1) "1 event" else "${count.to_str()} events"

## `1 row` or `N rows`.
rows_of : U64 -> Str
rows_of = |count| if (count == 1) "1 row" else "${count.to_str()} rows"

## Why a recording with this header is not given to the machine: it is not
## the whole run, or it was made at a setting the machine cannot use.
header_refusal : Recording.Stated, List((Str, List(Str))) -> Try({}, Model.TraceVerdict(state, event))
header_refusal = |stated, needs| {
	if stated.version != 1 {
		return Err(Unreadable("the recording's header has version ${stated.version.to_str()}, and this platform reads version 1"))
	}
	if stated.ended > 1 {
		return Err(Unreadable("the recording's header gives ended as ${stated.ended.to_str()}, which is neither 0 nor 1"))
	}
	if stated.lost != 0 or stated.ended == 0 {
		return Err(Incomplete({ lost: stated.lost, ended: stated.ended == 1 }))
	}
	for (key, accepted) in needs {
		wanted = if (accepted.is_empty()) "this machine accepts no value of it" else "this machine needs ${any_of(accepted)}"
		match stated.meta.get(key) {
			Ok(found) => if !accepted.contains(found) {
				return Err(Unreadable("the recording's ${key} is ${Str.inspect(found)}, and ${wanted}"))
			}
			Err(_) => {
				return Err(Unreadable("the recording does not state its ${key}, and ${wanted}"))
			}
		}
	}
	Ok({})
}

## Values in quotes as a choice: `"a"`, `"a" or "b"`, `"a", "b" or "c"`.
any_of : List(Str) -> Str
any_of = |values| {
	shown = values.map(|value| Str.inspect(value))
	match shown {
		[] => ""
		[only] => only
		[.. as first, last] => "${Str.join_with(first, ", ")} or ${last}"
	}
}

## What a `trace_target` says of a recording that was not accepted, on one
## line, the most telling part first, because the runner's reports quote
## the line that a failure starts with. An incomplete recording is told by
## what it lacks and an unreadable one by the reason. A rejection is the
## verdict with the index of its event and the number of events decoded,
## then the event and the states around it; the events before it are left
## out, because a recording holds thousands.
trace_rejection : Model.TraceVerdict(state, event), { events : U64, records : Try(U64, [Null]) } -> Str
trace_rejection = |verdict, { events: count, records }| {
	events = counted_events(count)
	match verdict {
		Accepted(_) => "recording accepted: ${events}"
		Violated({ rule, at, event, before, after }) => "recording rejected: Violated({ rule: ${Str.inspect(rule)}, at: ${at.to_str()} }) of ${events}; event ${at.to_str()}: ${Str.inspect(event)}; before: ${Str.inspect(before)}; after: ${Str.inspect(after)}"
		ViolatedAtStart({ rule, state }) => "recording rejected: ViolatedAtStart({ rule: ${Str.inspect(rule)} }) before any of ${events}; state: ${Str.inspect(state)}"
		Refused({ at, event, state, why }) => "recording rejected: Refused({ at: ${at.to_str()}, why: ${Str.inspect(why)} }) of ${events}; event ${at.to_str()}: ${Str.inspect(event)}; state: ${Str.inspect(state)}"
		Unfinished({ state }) => "recording rejected: Unfinished after ${events}; state: ${Str.inspect(state)}"
		Incomplete({ lost, ended }) => {
			all = match records {
				Ok(kept) => if (kept <= U64.highest - lost) "${lost.to_str()} of ${(kept + lost).to_str()} records" else "${lost.to_str()} records"
				Err(Null) => if (lost == 1) "1 record" else "${lost.to_str()} records"
			}
			if lost == 0 {
				"recording incomplete: the run did not end"
			} else if ended {
				"recording incomplete: lost ${all}"
			} else {
				"recording incomplete: lost ${all}, and the run did not end"
			}
		}
		Unreadable(problem) => "recording unreadable: ${problem}"
	}
}

## What a `trace_target` shows for a recording, which is not a file to read
## in an editor: what it states of itself, its verdict on one line, every
## row as it was saved beside its number, and every decoded event beside
## its index, the `at` of a rejection. The line for an accepted recording
## counts the goals it reached and names the others, so a run that reached
## none says so.
recording_listing : Recorded(state, event), List(U8) -> Str
recording_listing = |found, bytes| {
	{ verdict, events, snapshot_mode, .. } = found
	told = match verdict {
		Accepted({ state: _, reached: met, unreached }) => {
			all = met.len() + unreached.len()
			if all == 0 {
				"recording accepted: the machine has no goals"
			} else if unreached.is_empty() {
				"recording accepted: reached ${all.to_str()} of ${all.to_str()} goals"
			} else {
				count = if (met.is_empty()) "none" else met.len().to_str()
				"recording accepted: reached ${count} of ${all.to_str()} goals; not reached: ${quoted(unreached)}"
			}
		}
		refused => rejection_text(refused, found)
	}
	needed = match found.explained {
		Needed({ steps, without, .. }) if steps > 0 => ["hidden steps: ${steps.to_str()}; without them: ${without}"]
		_ => []
	}
	saved = match Recording.stated(bytes) {
		Err(_) => []
		Ok(stated) => {
			count = match stated.records {
				Ok(number) => if (number == 1) "1 record" else "${number.to_str()} records"
				Err(Null) => "an unknown number of records"
			}
			ending = if (stated.ended == 1) "the run ended" else "the run did not end"
			settings = stated.meta.to_list().map(|(key, value)| "${key}: ${Str.inspect(value)}")
			lines = Recording.listing(bytes, stated.rows_at)
			["states: version ${stated.version.to_str()}, ${count}, ${stated.lost.to_str()} lost, ${ending}", "meta: ${Str.join_with(settings, ", ")}", rows_of(lines.len())].concat(lines)
		}
	}
	shown = if (events.is_empty()) [] else [trace_listing(events)]
	prefix = if (snapshot_mode) ["sync_mode: snapshot (verdict holds relative to row 1; reachability from init not checked)"] else []
	Str.join_with(prefix.concat([told]).concat(needed).concat(saved).concat(shown), "\n")
}

## How many events a recording decodes to, then each event beside its index.
trace_listing : List(event) -> Str
trace_listing = |events| {
	var $lines = List.with_capacity(events.len() + 1)
	$lines = $lines.append(if (events.len() == 1) "1 event" else "${events.len().to_str()} events")
	var $at = 0.U64
	for event in events {
		$lines = $lines.append("${$at.to_str()}: ${Str.inspect(event)}")
		$at = $at + 1
	}
	Str.join_with($lines, "\n")
}

# ---------------------------------------------------------------------------
# The toolbox checked against a machine small enough to work out by hand: a
# counter that may go up to `top`, and a rule that says it stays below `limit`.
# ---------------------------------------------------------------------------

counter : U64, U64 -> Model.Machine(U64, [Up, Down])
counter = |top, limit| {
	init: 0,
	enabled: |n| if (n == 0) [Up] else if (n == top) [Down] else [Up, Down],
	step: |n, event| match event {
		Up => n + 1
		Down => n - 1
	},
	rules: [Model.always("stays below the limit", |n| n < limit), Model.sometimes("reaches three", |n| n == 3)],
}

expect Model.check(counter(3, 4), { depth: 10 }) == { verdict: Holds(Exhausted), states: 4, depth: 3 }
expect Model.check(counter(9, 10), { depth: 5 }) == { verdict: Holds(Bounded), states: 6, depth: 5 }
expect Model.check(counter(9, 5), { depth: 10 }) == { verdict: Violated({ rule: "stays below the limit", trace: [Up, Up, Up, Up, Up] }), states: 6, depth: 5 }
expect Model.check(counter(2, 4), { depth: 10 }) == { verdict: Unreached({ rule: "reaches three", extent: Exhausted }), states: 3, depth: 2 }
expect Model.check(counter(9, 10), { depth: 2 }) == { verdict: Unreached({ rule: "reaches three", extent: Bounded }), states: 3, depth: 2 }
expect Model.check(counter(9, 0), { depth: 10 }) == { verdict: Violated({ rule: "stays below the limit", trace: [] }), states: 1, depth: 0 }

# A depth that is exactly the distance of the farthest state is still
# `Bounded`: all four states were visited, and the last was not stepped from.
expect Model.check(counter(3, 4), { depth: 3 }) == { verdict: Holds(Bounded), states: 4, depth: 3 }
expect Model.check(counter(3, 4), { depth: 4 }) == { verdict: Holds(Exhausted), states: 4, depth: 3 }
expect Model.check(counter(3, 4), { depth: 0 }) == { verdict: Unreached({ rule: "reaches three", extent: Bounded }), states: 1, depth: 0 }

# Byte 0 picks the first enabled event, byte 1 the second.
expect Model.walk(counter(9, 10), [0, 0, 1, 0]) == { trace: [Up, Up, Down, Up], state: 2, reached: [], verdict: Completed }
expect Model.walk(counter(9, 2), [0, 0, 0, 0]) == { trace: [Up, Up], state: 2, reached: [], verdict: Violated({ rule: "stays below the limit" }) }
expect Model.walk(counter(9, 10), [0, 0, 0]).reached == ["reaches three"]

expect Model.replay(counter(9, 10), [Up, Up, Down]).verdict == Completed
expect Model.replay(counter(9, 10), [Up, Down, Down]) == { trace: [Up, Down], state: 0, reached: [], verdict: Disabled({ at: 2 }) }

# `walk_bytes` and `walk` are inverses on traces of enabled events.
expect walk_bytes(counter(9, 10), [Up, Up, Down, Up]) == Ok([0, 0, 1, 0])
expect walk_bytes(counter(9, 10), [Down]) == Err(Disabled({ at: 0 }))

## Any of the numbers below `size` can happen in any state, which holds the last.
pick_one : U64 -> Model.Machine(U64, U64)
pick_one = |size| { init: 0, enabled: |_| List.repeat(0, size).map_with_index(|_, index| index), step: |_, event| event, rules: [] }

# A saved input keeps its meaning whatever the number of enabled events, so a
# byte never means an event past the 256th, and `widest` tells of the rest.
expect {
	path = walk_path(pick_one(300), [0, 43, 44, 255])
	path.trace == [0, 43, 44, 255] and path.widest == 300 and walk_path(pick_one(200), [0, 43, 44, 255]).trace == [0, 43, 44, 55]
}
expect walk_bytes(pick_one(300), [255]) == Ok([255])
expect walk_bytes(pick_one(300), [255, 256]) == Err(BeyondByte({ at: 1 }))

# One step from anywhere: 3 is fine below a limit of 5, 4 steps over it, 7 is outside.
expect Model.step_from(counter(9, 5), 3) == Preserved({ events: 2, reached: ["reaches three"] })
expect Model.step_from(counter(9, 5), 4) == Broken({ rule: "stays below the limit", event: Up })
expect Model.step_from(counter(9, 5), 7) == Outside({ rule: "stays below the limit" })
expect step_report(counter(9, 5), 3).steps == 2
expect step_report(counter(9, 5), 4).steps == 1
expect step_report(counter(9, 5), 7).steps == 0

## A lift that jams when it reaches the top floor: every button still responds
## and nothing moves.
lift : Model.Machine(U64, [Up, Down])
lift = {
	init: 0,
	enabled: |_| [Up, Down],
	step: |floor, event| match event {
		Up => if (floor < 2) floor + 1 else floor
		Down => if (floor == 2 or floor == 0) floor else floor - 1
	},
	rules: [Model.at_rest("the lift never jams", |_| Bool.False)],
}

expect Model.check(lift, { depth: 10 }) == { verdict: Deadlock({ rule: "the lift never jams", trace: [Up, Up] }), states: 3, depth: 2 }
expect Model.walk(lift, [0, 1, 0, 0, 1, 1]).verdict == Deadlock({ rule: "the lift never jams" })
expect Model.walk(lift, [0, 1, 0]).verdict == Completed
expect Model.step_from(lift, 2) == Stuck({ rule: "the lift never jams" })

# A recorded run: `allows` is asked before each event and `finished` at the end.
counted : { allows : U64, [Up, Down] -> Try({}, Str), finished : U64 -> Bool }
counted = { allows: Model.allows_enabled(counter(9, 5)), finished: |n| n == 0 }

expect Model.check_trace(counter(9, 5), counted, [Up, Up, Up, Down, Down, Down]) == Accepted({ state: 0, reached: ["reaches three"], unreached: [] })
expect Model.check_trace(counter(9, 5), counted, [Up, Down]) == Accepted({ state: 0, reached: [], unreached: ["reaches three"] })
expect Model.check_trace(counter(9, 5), counted, [Up, Up, Up, Up, Up, Up]) == Violated({ rule: "stays below the limit", at: 4, event: Up, before: 4, after: 5 })
expect Model.check_trace(counter(9, 5), counted, [Up, Down, Down, Up]) == Refused({ at: 2, event: Down, state: 0, why: "not among the events enabled here" })
expect Model.check_trace(counter(9, 5), counted, [Up, Up]) == Unfinished({ state: 2 })
expect Model.check_trace(counter(9, 0), counted, [Up]) == ViolatedAtStart({ rule: "stays below the limit", state: 0 })
expect Model.check_trace(counter(9, 5), counted, []).is_accepted()
expect !Model.check_trace(counter(9, 5), counted, [Up]).is_accepted()

# A rejection names its event by index and leaves the events before it out.
expect trace_rejection(Model.check_trace(counter(9, 5), counted, [Up, Up, Up, Up, Up, Up]), { events: 6, records: Err(Null) }) == "recording rejected: Violated({ rule: \"stays below the limit\", at: 4 }) of 6 events; event 4: Up; before: 4; after: 5"
expect trace_rejection(Model.check_trace(counter(9, 5), counted, [Up, Down, Down, Up]), { events: 4, records: Err(Null) }) == "recording rejected: Refused({ at: 2, why: \"not among the events enabled here\" }) of 4 events; event 2: Down; state: 0"
expect trace_rejection(Model.check_trace(counter(9, 5), counted, [Up]), { events: 1, records: Err(Null) }) == "recording rejected: Unfinished after 1 event; state: 1"
expect trace_rejection(Model.check_trace(counter(9, 0), counted, [Up]), { events: 1, records: Err(Null) }) == "recording rejected: ViolatedAtStart({ rule: \"stays below the limit\" }) before any of 1 event; state: 0"
expect trace_listing([Up, Down]) == "2 events\n0: Up\n1: Down"
expect trace_listing(counted_none) == "0 events"

# A recording the machine was not given: what it lacks.
partial : { lost : U64, ended : Bool } -> Model.TraceVerdict(U64, [Up, Down])
partial = |found| Incomplete(found)

expect trace_rejection(partial({ lost: 3, ended: Bool.True }), { events: 0, records: Ok(676) }) == "recording incomplete: lost 3 of 679 records"
expect trace_rejection(partial({ lost: 1, ended: Bool.True }), { events: 0, records: Ok(13) }) == "recording incomplete: lost 1 of 14 records"
expect trace_rejection(partial({ lost: 1, ended: Bool.True }), { events: 0, records: Err(Null) }) == "recording incomplete: lost 1 record"
expect trace_rejection(partial({ lost: 2, ended: Bool.True }), { events: 0, records: Ok(U64.highest) }) == "recording incomplete: lost 2 records"
expect trace_rejection(partial({ lost: 0, ended: Bool.False }), { events: 0, records: Ok(9) }) == "recording incomplete: the run did not end"
expect trace_rejection(partial({ lost: 2, ended: Bool.False }), { events: 0, records: Ok(5) }) == "recording incomplete: lost 2 of 7 records, and the run did not end"
expect any_of(["debug"]) == "\"debug\""
expect any_of(["debug", "frames"]) == "\"debug\" or \"frames\""
expect any_of(["full", "hashed", "none"]) == "\"full\", \"hashed\" or \"none\""

counted_none : List([Up, Down])
counted_none = []

# Telemetry lasso step-purpose alignment (`cycle_start_step = stem.len() + 1`).
expect step_trace_purpose("counterexample", Bool.False, 0, 0) == "counterexample"
expect step_trace_purpose("counterexample", Bool.True, 0, 0) == "lasso_cycle"
expect step_trace_purpose("counterexample", Bool.True, 0, 1) == "lasso_cycle"
expect step_trace_purpose("counterexample", Bool.True, 2, 0) == "lasso_stem"
expect step_trace_purpose("counterexample", Bool.True, 2, 1) == "lasso_stem"
expect step_trace_purpose("counterexample", Bool.True, 2, 2) == "lasso_stem"
expect step_trace_purpose("counterexample", Bool.True, 2, 3) == "lasso_cycle"

# Little-endian 64-bit word assembly for 128-bit BLAKE3 fingerprints.
expect read_le_u64([1, 2, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0], 0) == 513
expect read_le_u64([1, 2, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0], 8) == 3

# POR auto-disable reasons on step, temporal/liveness, and Fingerprint128 rules.
expect {
	opts : Model.Options(U64, [Up, Down], U64)
	opts = { depth: 5, key: itself, independent: Independent(|a, b| a != b) }
	match resolve_por(opts, sorted([Model.step_always("s", |_| Bool.True), Model.eventually("e", |_| Bool.True)])) {
		AutoDisabled(reasons) => reasons.len() == 2
		_ => Bool.False
	}
}

# -- Mutant target name validation -------------------------------------------

validate_mutant_names : List(Model.Mutant(state, event)) -> {}
validate_mutant_names = |mutants| {
	var $seen = Set.empty()
	for mutant in mutants {
		if mutant.name.is_empty() or mutant.name == "baseline" {
			crash "Model mutants: mutant names must be non-empty and cannot be \"baseline\""
		}
		if $seen.contains(mutant.name) {
			crash "Model mutants: duplicate mutant name \"${mutant.name}\""
		}
		$seen = $seen.insert(mutant.name)
	}
}

# -- Crash snapshot encoding (`MSNP`, telemetry tag 28) -----------------------

msnp_state_cap : U64
msnp_state_cap = 8192

msnp_event_cap : U64
msnp_event_cap = 1024

msnp_trace_cap : U64
msnp_trace_cap = 53248

cap_utf8_bytes : Str, U64 -> List(U8)
cap_utf8_bytes = |text, limit| {
	bytes = text.to_utf8()
	if bytes.len() <= limit {
		return bytes
	}
	if limit == 0 {
		return []
	}
	var $end = limit
	if (bytes.get($end) ?? 0).bitwise_and(0xC0) == 0x80 {
		while $end > 0 {
			$end = $end - 1
			if (bytes.get($end) ?? 0).bitwise_and(0xC0) != 0x80 {
				break
			}
		}
	}
	bytes.take_first($end)
}

write_le_u32 : U64 -> List(U8)
write_le_u32 = |value| {
	n = U64.min(value, 4_294_967_295).to_u32_wrap()
	[
		n.bitwise_and(0xFF).to_u8_wrap(),
		n.shr_wrap(8).bitwise_and(0xFF).to_u8_wrap(),
		n.shr_wrap(16).bitwise_and(0xFF).to_u8_wrap(),
		n.shr_wrap(24).bitwise_and(0xFF).to_u8_wrap(),
	]
}

append_trace_line : Str, Str, U64 -> Str
append_trace_line = |existing, next_event, cap| {
	if Str.count_utf8_bytes(existing) >= cap {
		return existing
	}
	if existing.is_empty() {
		next_event
	} else {
		"${existing}\n${next_event}"
	}
}

join_trace_lines : List(event), (event -> Str), U64 -> Str
join_trace_lines = |trace, show_event, cap| {
	var $out = ""
	for ev in trace {
		$out = append_trace_line($out, show_event(ev), cap)
		if Str.count_utf8_bytes($out) >= cap {
			break
		}
	}
	$out
}

msnp_bytes : U8, U64, Str, Str, Str -> List(U8)
msnp_bytes = |phase, depth, state_text, event_text, trace_text| {
	state_slice = cap_utf8_bytes(state_text, msnp_state_cap)
	event_slice = cap_utf8_bytes(event_text, msnp_event_cap)
	trace_slice = cap_utf8_bytes(trace_text, msnp_trace_cap)
	[77, 83, 78, 80, phase]
		.concat(write_le_u32(depth))
		.concat(write_le_u32(state_slice.len()))
		.concat(write_le_u32(event_slice.len()))
		.concat(write_le_u32(trace_slice.len()))
		.concat(state_slice)
		.concat(event_slice)
		.concat(trace_slice)
}

emit_msnp! : U8, U64, Str, Str, Str => {}
emit_msnp! = |phase, depth, state_text, event_text, trace_text| {
	Telemetry.emit!(28, msnp_bytes(phase, depth, state_text, event_text, trace_text))
}

# Diagnostic replay must stop at the same forbidden rest as the normal walk.
walk_rest_failure! : Model.Machine(state, event), List(Held(state)), state, U64, Str => [Fine, Broken(Str)]
	where [state.is_eq : state, state -> Bool]
walk_rest_failure! = |machine, rules, state, depth, trace_str| {
	if !rules.is_empty() {
		state_str = Str.inspect(state)
		emit_msnp!(4, depth, state_str, "", trace_str)
		options = (machine.enabled)(state)
		var $moved = Bool.False
		for ev in options {
			ev_str = Str.inspect(ev)
			emit_msnp!(4, depth, state_str, ev_str, trace_str)
			if (machine.step)(state, ev) != state {
				$moved = Bool.True
				break
			}
		}
		if !$moved {
			emit_msnp!(4, depth, state_str, "", trace_str)
			return first_broken(rules, state)
		}
	}
	Fine
}

## Execute `walk_target` either on the allocation-free hot loop (`diagnostic == Bool.False`)
## or emitting tag-28 `"MSNP"` (`phase = 4`) pre-step snapshots (`diagnostic == Bool.True`).
walk_run_with_diagnostic! : Model.Machine(state, event), List(U8), Bool => Model.Run(state, event)
	where [state.is_eq : state, state -> Bool]
walk_run_with_diagnostic! = |machine, bytes, diagnostic| {
	if !diagnostic {
		path = walk_path(machine, bytes)
		note_walk_choices!(path.widest)
		return strict(path)
	}
	rules = sorted(machine.rules)
	var $state = machine.init
	var $trace = []
	var $trace_str = ""
	emit_msnp!(4, 0, Str.inspect($state), "", $trace_str)
	var $reached = reached(rules.goals, $state, [])
	match first_broken(rules.always, $state) {
		Broken(rule) => {
			return { trace: $trace, state: $state, reached: $reached, verdict: Violated({ rule: rule }) }
		}
		Fine => {}
	}
	match walk_rest_failure!(machine, rules.rest, $state, $trace.len(), $trace_str) {
		Broken(rule) => return {
			trace: $trace,
			state: $state,
			reached: $reached,
			verdict: Deadlock({ rule: rule }),
		}
		Fine => {}
	}
	for byte in bytes {
		state_str = Str.inspect($state)
		depth = $trace.len()
		emit_msnp!(4, depth, state_str, "", $trace_str)
		options = (machine.enabled)($state)
		count = options.len()
		if count == 0 {
			break
		}
		note_walk_choices!(count)
		event = match options.get(byte.to_u64() % count) {
			Ok(ev) => ev
			Err(_) => {
				break
			}
		}
		ev_str = Str.inspect(event)
		emit_msnp!(4, depth, state_str, ev_str, $trace_str)
		after = (machine.step)($state, event)
		step = { before: $state, event, after }
		emit_msnp!(4, depth, Str.inspect(after), ev_str, $trace_str)
		$state = after
		$trace = $trace.append(event)
		$trace_str = append_trace_line($trace_str, ev_str, msnp_trace_cap)
		either_broken = match first_broken(rules.always, $state) {
			Fine => first_broken(rules.step_always, step)
			Broken(rule) => Broken(rule)
		}
		match either_broken {
			Broken(rule) => {
				return { trace: $trace, state: $state, reached: $reached, verdict: Violated({ rule: rule }) }
			}
			Fine => {}
		}
		$reached = reached(rules.step_goals, step, reached(rules.goals, $state, $reached))
		match walk_rest_failure!(machine, rules.rest, $state, $trace.len(), $trace_str) {
			Broken(rule) => return {
				trace: $trace,
				state: $state,
				reached: $reached,
				verdict: Deadlock({ rule: rule }),
			}
			Fine => {}
		}
	}
	{ trace: $trace, state: $state, reached: $reached, verdict: Completed }
}

# -- Symbolic target orchestration & telemetry -------------------------------

no_probe_events : state -> List(event)
no_probe_events = |_| []

encode_sym : a -> List(SymbolicShape.Token) where [a.Solve.Symbolic]
encode_sym = |value| {
	Shape : a
	enc = Shape.encoder_for(SymbolicShape.Format.Default)
	match enc(value, []) {
		Ok(toks) => toks
	}
}

trim_ascii : Str -> Str
trim_ascii = |s| {
	bytes = s.to_utf8()
	is_ws = |b| b == 32 or b == 9 or b == 13 or b == 10
	var $start = 0.U64
	var $end = bytes.len()
	while $start < $end and is_ws(bytes.get($start) ?? 0) {
		$start = $start + 1
	}
	while $end > $start and is_ws(bytes.get($end - 1) ?? 0) {
		$end = $end - 1
	}
	Str.from_utf8_lossy(bytes.sublist({ start: $start, len: $end - $start }))
}

lower_machine : Model.SymbolicMachine(state, event) -> SymbolicModel.Machine(state, event)
	where [state.Solve.Symbolic, event.Solve.Symbolic]
lower_machine = |machine| {
	state_domain = Solve.domain(machine.vars)
	{
		state_domain,
		event_domains: machine.actions.map(|a| Solve.domain(a.event)),
		vars: machine.vars,
		init: machine.init,
		same: state_domain.equal,
		choose: machine.choose,
		share: machine.share,
		actions: machine.actions,
		rules: Model.sort_rules(machine.rules),
	}
}

effective_symbolic_certify : Solve.Certify, [Forced, Default] -> Solve.Certify
effective_symbolic_certify = |requested, override| match override {
	Forced => Always
	Default => requested
}

symbolic_problem_verdicts : SymbolicModel.Problem -> { claim_verdict : Str, run_verdict : Str }
symbolic_problem_verdicts = |problem| match problem {
	InvalidProof(_) => { claim_verdict: "InvalidProof", run_verdict: "InvalidProof" }
	Disagreement => { claim_verdict: "Disagreement", run_verdict: "Disagreement" }
	_ => { claim_verdict: "Problem", run_verdict: "Error" }
}

SymbolicGoalPlan(state, event) : {
	verdict : Str,
	status : U8,
	unchecked_goals_note : [None, UncheckedGoals(U64)],
	witnesses : List({ trace_id : U64, name : Str, states : List(state), trace : List(event) }),
	goal_statuses : Dict(Str, [ReachedGoal(U64), UnreachedGoal]),
}

plan_symbolic_goals : {
	base_verdict : Str,
	base_status : U8,
	safety_held : Bool,
	check_goals : [Ignore, CheckWithin(U64)],
	goal_count : U64,
	goals : List(SymbolicModel.GoalCheck(state, event)),
} -> SymbolicGoalPlan(state, event)
plan_symbolic_goals = |{ base_verdict, base_status, safety_held, check_goals, goal_count, goals }| {
	if !safety_held {
		return {
			verdict: base_verdict,
			status: base_status,
			unchecked_goals_note: None,
			witnesses: [],
			goal_statuses: Dict.empty(),
		}
	}
	match check_goals {
		Ignore => {
			note = if goal_count > 0 {
				UncheckedGoals(goal_count)
			} else {
				None
			}
			{
				verdict: base_verdict,
				status: base_status,
				unchecked_goals_note: note,
				witnesses: [],
				goal_statuses: Dict.empty(),
			}
		}
		CheckWithin(_) => {
			var $next_trace_id = 2.U64
			var $witnesses = []
			var $statuses = Dict.empty()
			var $has_unreached = Bool.False
			var $has_gave_up = Bool.False
			for entry in goals {
				match entry.verdict {
					Reached({ depth: _, trace, states }) => {
						tid = $next_trace_id
						$next_trace_id = $next_trace_id + 1
						$witnesses = $witnesses.append({ trace_id: tid, name: entry.name, states, trace })
						$statuses = $statuses.insert(entry.name, ReachedGoal(tid))
					}
					Unreached(_) | NoSuchGoal => {
						$has_unreached = Bool.True
						$statuses = $statuses.insert(entry.name, UnreachedGoal)
					}
					GaveUp(_) => {
						$has_gave_up = Bool.True
						$statuses = $statuses.insert(entry.name, UnreachedGoal)
					}
				}
			}
			(final_verdict, final_status) = if $has_unreached {
				("Unreached", 1.U8)
			} else if $has_gave_up {
				("GaveUp", 1.U8)
			} else {
				(base_verdict, base_status)
			}
			{
				verdict: final_verdict,
				status: final_status,
				unchecked_goals_note: None,
				witnesses: $witnesses,
				goal_statuses: $statuses,
			}
		}
	}
}

run_prove_inductive_target! : Model.ProveInductiveTarget(state, event), [Forced, Default] => U8
	where [state.Solve.Symbolic, event.Solve.Symbolic]
run_prove_inductive_target! = |config, certify_override| {
	lowered = lower_machine(config.machine)
	goal_count = lowered.rules.goals.len() + lowered.rules.step_goals.len()
	opts : SymbolicModel.InductiveOptions
	opts = {
		budget: config.budget,
		certify: effective_symbolic_certify(config.certify, certify_override),
		vacuity: config.vacuity,
		check_goals: config.check_goals,
	}
	match SymbolicModel.prove_inductive_with_metrics(lowered, opts) {
		Err(problem) => report_symbolic_problem!(config, "symbolic_inductive", "null", "null", lowered.actions.len(), problem)
		Ok(res) => {
			(cx_rule, cx_states, cx_trace) = match res.counterexample {
				Counterexample(cx) => (cx.rule, cx.states, cx.trace)
				NoCounterexample => ("", [], [])
			}
			(verdict, status, safety_held, extent, bounded_reason, max_depth, actions_checked, rule_verdict, blamed_rule) = match res.verdict {
				Proved(r) => ("Proved", 0, Bool.True, Telemetry.string("Proved"), "null", "1", r.actions_checked, "held", None)
				Vacuous(_) => ("Vacuous", 1, Bool.False, "null", "null", "0", lowered.actions.len(), "unchecked", None)
				VacuousAction(_) => ("VacuousAction", 2, Bool.False, "null", "null", "1", lowered.actions.len(), "unchecked", None)
				BaseViolated(v) => ("BaseViolated", 2, Bool.False, "null", "null", "0", lowered.actions.len(), "unchecked", Some(v.rule))
				BaseCrashes(v) => ("BaseCrashes", 2, Bool.False, "null", "null", "0", lowered.actions.len(), "unchecked", Some(v.rule))
				BaseDeadlock(v) => ("BaseDeadlock", 2, Bool.False, "null", "null", "0", lowered.actions.len(), "unchecked", Some(v.rule))
				NotInductive(v) => ("NotInductive", 1, Bool.False, "null", "null", "1", lowered.actions.len(), "unchecked", Some(v.rule))
				StepCrashes(v) => (
					"StepCrashes",
					2,
					Bool.False,
					"null",
					"null",
					"1",
					lowered.actions.len(),
					"unchecked",
					match v.origin {
						Rule(name) => Some(name)
						Guard | Step => None
					},
				)
				Stuck(v) => ("Stuck", 2, Bool.False, "null", "null", "0", lowered.actions.len(), "unchecked", Some(v.rule))
				WeakProgressWitness(_) => ("WeakProgressWitness", 1, Bool.False, "null", "null", "0", lowered.actions.len(), "unchecked", None)
				GaveUp(_) => ("GaveUp", 1, Bool.False, "null", Telemetry.string("budget"), "null", lowered.actions.len(), "unchecked", None)
			}
			match res.verdict {
				Vacuous(_) => note_no_step!()
				Proved({ not_reached, looked_within, .. }) => note_not_reached!(not_reached, looked_within, res.action_vacuity, config.show_event)
				_ => {}
			}
			report_symbolic_run!({
				mode: "symbolic_inductive",
				verdict,
				status,
				safety_held,
				extent,
				bounded_reason,
				depth_limit: "null",
				max_depth_reached: max_depth,
				k_bound: "1",
				actions_checked,
				paired_target_name: config.paired_target_name,
				rule_verdict,
				blamed_rule,
				cx_rule,
				cx_states,
				cx_trace,
				rules: config.machine.rules,
				claims: res.claims,
				action_vacuity: res.action_vacuity,
				check_goals: config.check_goals,
				goal_count,
				goals: res.goals,
				same: lowered.same,
				show_state: config.show_state,
				show_event: config.show_event,
				state_fields: config.state_fields,
			})
		}
	}
}

run_bmc_target! : Model.BmcTarget(state, event), [Forced, Default] => U8
	where [state.Solve.Symbolic, event.Solve.Symbolic]
run_bmc_target! = |config, certify_override| {
	lowered = lower_machine(config.machine)
	goal_count = lowered.rules.goals.len() + lowered.rules.step_goals.len()
	depth_limit = Telemetry.unsigned(config.depth)
	opts : SymbolicModel.BmcOptions
	opts = {
		depth: config.depth,
		budget: config.budget,
		certify: effective_symbolic_certify(config.certify, certify_override),
		vacuity: config.vacuity,
		check_goals: config.check_goals,
	}
	match SymbolicModel.bmc_with_metrics(lowered, opts) {
		Err(problem) => report_symbolic_problem!(config, "symbolic_bmc", depth_limit, "null", lowered.actions.len(), problem)
		Ok(res) => {
			(verdict, status, safety_held, extent, bounded_reason, max_depth, rule_verdict, blamed_rule, cx_rule, cx_states, cx_trace) = match res.verdict {
				Holds(r) => ("Holds", if (r.longest_run == 0) 1 else 4, Bool.True, Telemetry.string("Bounded"), Telemetry.string("max_steps"), r.longest_run.to_str(), "bounded", None, "", [], [])
				Vacuous(_) => ("Vacuous", 1, Bool.False, Telemetry.string("Exhausted"), "null", "0", "unchecked", None, "", [], [])
				VacuousAction(_) => ("VacuousAction", 2, Bool.False, "null", "null", "null", "unchecked", None, "", [], [])
				Violated(v) => ("Violated", 2, Bool.False, "null", "null", v.depth.to_str(), "unchecked", Some(v.rule), v.rule, v.states, v.trace)
				Deadlock(v) => ("Deadlock", 2, Bool.False, "null", "null", v.depth.to_str(), "unchecked", Some(v.rule), v.rule, v.states, v.trace)
				Crashes(v) => ("Crashes", 2, Bool.False, "null", "null", v.depth.to_str(), "unchecked", None, "crash", v.states, v.trace)
				WeakProgressWitness(v) => ("WeakProgressWitness", 1, Bool.False, "null", "null", v.depth.to_str(), "unchecked", None, "progress_witness", v.states, v.trace)
				GaveUp(v) => ("GaveUp", 1, Bool.False, "null", Telemetry.string("budget"), v.depth.to_str(), "unchecked", None, "", [], [])
			}
			match res.verdict {
				Vacuous(_) => note_no_step!()
				Holds({ longest_run: 0, .. }) => note!("caveat", "no_step_taken", "The depth limit is 0, so no step was taken and nothing was tested. Raise `depth`.", [])
				Holds({ depth, longest_run, .. }) if longest_run < depth =>
					note!(
						"info",
						"longest_run",
						"The longest run found has ${longest_run.to_str()} steps, although the bound is ${depth.to_str()}. The machine may stop there: check that it should.",
						[("steps", longest_run.to_str()), ("depth", Telemetry.unsigned(depth))],
					)
				_ => {}
			}
			report_symbolic_run!({
				mode: "symbolic_bmc",
				verdict,
				status,
				safety_held,
				extent,
				bounded_reason,
				depth_limit,
				max_depth_reached: max_depth,
				k_bound: "null",
				actions_checked: lowered.actions.len(),
				paired_target_name: config.paired_target_name,
				rule_verdict,
				blamed_rule,
				cx_rule,
				cx_states,
				cx_trace,
				rules: config.machine.rules,
				claims: res.claims,
				action_vacuity: res.action_vacuity,
				check_goals: config.check_goals,
				goal_count,
				goals: res.goals,
				same: lowered.same,
				show_state: config.show_state,
				show_event: config.show_event,
				state_fields: config.state_fields,
			})
		}
	}
}

run_prove_k_inductive_target! : Model.ProveKInductiveTarget(state, event), [Forced, Default] => U8
	where [state.Solve.Symbolic, event.Solve.Symbolic]
run_prove_k_inductive_target! = |config, certify_override| {
	lowered = lower_machine(config.machine)
	goal_count = lowered.rules.goals.len() + lowered.rules.step_goals.len()
	depth_limit = Telemetry.unsigned(config.max_k)
	opts : SymbolicModel.KInductiveOptions
	opts = {
		max_k: config.max_k,
		budget: config.budget,
		certify: effective_symbolic_certify(config.certify, certify_override),
		vacuity: config.vacuity,
		check_goals: config.check_goals,
	}
	match SymbolicModel.prove_k_inductive_with_metrics(lowered, opts) {
		Err(problem) => report_symbolic_problem!(config, "symbolic_k_inductive", depth_limit, depth_limit, lowered.actions.len(), problem)
		Ok(res) => {
			(verdict, status, safety_held, extent, bounded_reason, max_depth, k_bound, rule_verdict, blamed_rule, cx_rule, cx_states, cx_trace) = match res.verdict {
				Proved(r) => ("Proved", 0, Bool.True, Telemetry.string("Proved"), "null", r.k.to_str(), r.k.to_str(), "held", None, "", [], [])
				Vacuous(_) => ("Vacuous", 1, Bool.False, "null", "null", "0", "null", "unchecked", None, "", [], [])
				VacuousAction(_) => ("VacuousAction", 2, Bool.False, "null", "null", config.max_k.to_str(), config.max_k.to_str(), "unchecked", None, "", [], [])
				Violated(v) => ("Violated", 2, Bool.False, "null", "null", v.depth.to_str(), (v.depth + 1).to_str(), "unchecked", Some(v.rule), v.rule, v.states, v.trace)
				Deadlock(v) => ("Deadlock", 2, Bool.False, "null", "null", v.depth.to_str(), (v.depth + 1).to_str(), "unchecked", Some(v.rule), v.rule, v.states, v.trace)
				Crashes(v) => ("Crashes", 2, Bool.False, "null", "null", v.depth.to_str(), (v.depth + 1).to_str(), "unchecked", None, "crash", v.states, v.trace)
				NotInductive(v) => ("NotInductive", 1, Bool.False, "null", "null", v.k.to_str(), v.k.to_str(), "unchecked", Some(v.rule), v.rule, v.states, v.trace)
				InductiveCrashes(v) => ("InductiveCrashes", 2, Bool.False, "null", "null", v.k.to_str(), v.k.to_str(), "unchecked", None, "crash", v.states, v.trace)
				Stuck(v) => ("Stuck", 2, Bool.False, "null", "null", v.k.to_str(), v.k.to_str(), "unchecked", Some(v.rule), v.rule, v.states, v.trace)
				WeakProgressWitness(v) => ("WeakProgressWitness", 1, Bool.False, "null", "null", v.k.to_str(), v.k.to_str(), "unchecked", None, "progress_witness", v.states, v.trace)
				GaveUp(v) => ("GaveUp", 1, Bool.False, "null", Telemetry.string("budget"), v.k.to_str(), v.k.to_str(), "unchecked", None, "", [], [])
			}
			match res.verdict {
				Vacuous(_) => note_no_step!()
				Proved({ not_reached, looked_within, .. }) => note_not_reached!(not_reached, looked_within, res.action_vacuity, config.show_event)
				_ => {}
			}
			report_symbolic_run!({
				mode: "symbolic_k_inductive",
				verdict,
				status,
				safety_held,
				extent,
				bounded_reason,
				depth_limit,
				max_depth_reached: max_depth,
				k_bound,
				actions_checked: lowered.actions.len(),
				paired_target_name: config.paired_target_name,
				rule_verdict,
				blamed_rule,
				cx_rule,
				cx_states,
				cx_trace,
				rules: config.machine.rules,
				claims: res.claims,
				action_vacuity: res.action_vacuity,
				check_goals: config.check_goals,
				goal_count,
				goals: res.goals,
				same: lowered.same,
				show_state: config.show_state,
				show_event: config.show_event,
				state_fields: config.state_fields,
			})
		}
	}
}

report_symbolic_problem! : { name : Str, machine : Model.SymbolicMachine(state, event), show_state : state -> Str, show_event : event -> Str, state_fields : state -> List(Field), budget : U64, paired_target_name : Str, .. }, Str, Str, Str, U64, SymbolicModel.Problem => U8
report_symbolic_problem! = |config, mode, depth_limit, k_bound, actions_checked, problem| {
	{ claim_verdict, run_verdict } = symbolic_problem_verdicts(problem)
	Telemetry.row!(11, [("claim_index", "0")])
	Telemetry.row!(
		7,
		[
			("claim_index", "0"),
			("name", Telemetry.string("validate_machine")),
			("query_kind", Telemetry.string(mode)),
			("verdict", Telemetry.string(claim_verdict)),
			("certified", "false"),
			("certify_requested", "false"),
			("vacuous", "false"),
			("vacuity_status", Telemetry.string("not_applicable")),
			("necessity_status", Telemetry.string("not_checked")),
			("proof_steps", "null"),
			("conflict_budget", Telemetry.unsigned(config.budget)),
			("error_message", Telemetry.string(Str.inspect(problem))),
		],
	)
	report_symbolic_run!({
		mode,
		verdict: run_verdict,
		status: 3,
		safety_held: Bool.False,
		extent: "null",
		bounded_reason: "null",
		depth_limit,
		max_depth_reached: "null",
		k_bound,
		actions_checked,
		paired_target_name: config.paired_target_name,
		rule_verdict: "unchecked",
		blamed_rule: None,
		cx_rule: "",
		cx_states: [],
		cx_trace: [],
		rules: config.machine.rules,
		claims: [],
		action_vacuity: [],
		check_goals: Ignore,
		goal_count: 0,
		goals: [],
		same: config.machine.same,
		show_state: config.show_state,
		show_event: config.show_event,
		state_fields: config.state_fields,
	})
}

emit_symbolic_trace! : {
	trace_id : U64,
	purpose : Str,
	rule_name : Str,
	states : List(state),
	trace : List(event),
	same : state, state -> Solve.Claim,
	show_state : state -> Str,
	show_event : event -> Str,
	state_fields : state -> List(Field),
} => {}
emit_symbolic_trace! = |{ trace_id, purpose, rule_name, states, trace, same, show_state, show_event, state_fields }| {
	if states.is_empty() {
		return {}
	}
	safe_show = |st| match same(st, st).eval() {
		Ok(_) => show_state(st)
		Err(_) => "<crashed>"
	}
	safe_fields = |st| match same(st, st).eval() {
		Ok(_) => state_fields(st)
		Err(_) => []
	}
	s0 = states.get(0) ?? crash "non-empty states"
	sum0 = safe_show(s0)
	f0 = safe_fields(s0)
	triggers0 = if trace.is_empty() {
		[rule_name]
	} else {
		[]
	}
	emit_trace_step_row!(trace_id, purpose, rule_name, 0, "null", sum0, f0, sum0, f0, [], [], "null", triggers0)
	var $prev_sum = sum0
	var $prev_fields = f0
	var $step_idx = 0
	while $step_idx < trace.len() {
		ev = trace.get($step_idx) ?? crash "valid trace index"
		next_state = states.get($step_idx + 1) ?? s0
		next_sum = safe_show(next_state)
		next_fields = safe_fields(next_state)
		hits = if $step_idx + 1 == trace.len() {
			[rule_name]
		} else {
			[]
		}
		emit_trace_step_row!(trace_id, purpose, rule_name, $step_idx + 1, Telemetry.string(show_event(ev)), $prev_sum, $prev_fields, next_sum, next_fields, [], [], "null", hits)
		$prev_sum = next_sum
		$prev_fields = next_fields
		$step_idx = $step_idx + 1
	}
}

report_symbolic_run! : {
	mode : Str,
	verdict : Str,
	status : U8,
	safety_held : Bool,
	extent : Str,
	bounded_reason : Str,
	depth_limit : Str,
	max_depth_reached : Str,
	k_bound : Str,
	actions_checked : U64,
	paired_target_name : Str,
	rule_verdict : Str,
	blamed_rule : [None, Some(Str)],
	cx_rule : Str,
	cx_states : List(state),
	cx_trace : List(event),
	rules : List(Model.Rule(state, event, Solve.Claim)),
	claims : List(SymbolicModel.ClaimMetric),
	action_vacuity : List(SymbolicModel.ActionVacuity(event)),
	check_goals : [Ignore, CheckWithin(U64)],
	goal_count : U64,
	goals : List(SymbolicModel.GoalCheck(state, event)),
	same : state, state -> Solve.Claim,
	show_state : state -> Str,
	show_event : event -> Str,
	state_fields : state -> List(Field),
} => U8
report_symbolic_run! = |info| {
	goal_plan = plan_symbolic_goals({
		base_verdict: info.verdict,
		base_status: info.status,
		safety_held: info.safety_held,
		check_goals: info.check_goals,
		goal_count: info.goal_count,
		goals: info.goals,
	})
	match goal_plan.unchecked_goals_note {
		UncheckedGoals(count) => Telemetry.row!(
			29,
			[
				("severity", Telemetry.string("caveat")),
				("code", Telemetry.string("symbolic_goals_unchecked")),
				("trust_level", Telemetry.string("caveat")),
				("message", Telemetry.string("Symbolic verification checked safety without checking ${count.to_str()} declared sometimes/step_sometimes goal(s); pass check_goals: CheckWithin(depth) to synthesize goal witnesses.")),
			],
		)
		None => {}
	}
	var $claim_idx = 0.U64
	for claim in info.claims {
		proof_steps_json = match claim.proof_steps {
			Ok(steps) => Telemetry.unsigned(steps)
			Err(NotCertified) => "null"
		}
		Telemetry.row!(11, [("claim_index", $claim_idx.to_str())])
		Telemetry.row!(
			7,
			[
				("claim_index", $claim_idx.to_str()),
				("name", Telemetry.string(claim.name)),
				("query_kind", Telemetry.string(claim.query_kind)),
				("verdict", Telemetry.string(claim.verdict)),
				("certified", Telemetry.boolean(claim.certified)),
				("certify_requested", Telemetry.boolean(claim.certify_requested)),
				("vacuous", Telemetry.boolean(claim.vacuous)),
				("vacuity_status", Telemetry.string(claim.vacuity_status)),
				("necessity_status", Telemetry.string(claim.necessity_status)),
				("proof_steps", proof_steps_json),
				("conflict_budget", Telemetry.unsigned(claim.budget)),
				("input_bits", claim.bits.to_str()),
				("solver_variables", claim.vars.to_str()),
				("clauses", claim.clauses.to_str()),
				("conflicts", claim.effort.conflicts.to_str()),
				("decisions", claim.effort.decisions.to_str()),
				("propagations", claim.effort.propagations.to_str()),
				("restarts", claim.effort.restarts.to_str()),
			],
		)
		$claim_idx = $claim_idx + 1
	}
	var $seen_event_names = Set.empty()
	for entry in info.action_vacuity {
		base_name = match entry.event_sample {
			Sample(ev) => (info.show_event)(ev)
			NoSample => "action_${entry.action_index.to_str()}"
		}
		event_name = if base_name.is_empty() or $seen_event_names.contains(base_name) {
			"${base_name}#${entry.action_index.to_str()}"
		} else {
			base_name
		}
		$seen_event_names = $seen_event_names.insert(event_name)
		(times_enabled, times_disabled) = match entry.status {
			Satisfiable => ("1", "0")
			Vacuous => ("0", "1")
		}
		Telemetry.row!(
			4,
			[
				("event_name", Telemetry.string(event_name)),
				("times_enabled", times_enabled),
				("times_taken", "0"),
				("times_disabled", times_disabled),
				("self_loops", "0"),
				("rules_violated_json", json_words([])),
				("rules_reached_json", json_words([])),
			],
		)
	}
	Telemetry.row!(
		1,
		[
			("mode", Telemetry.string(info.mode)),
			("verdict", Telemetry.string(goal_plan.verdict)),
			("extent", info.extent),
			("bounded_reason", info.bounded_reason),
			("depth_limit", info.depth_limit),
			("max_depth_reached", info.max_depth_reached),
			("k_bound", info.k_bound),
			("actions_checked", info.actions_checked.to_str()),
			("paired_target_name", Telemetry.string(info.paired_target_name)),
		],
	)
	has_trace = !info.cx_states.is_empty()
	if has_trace {
		emit_symbolic_trace!({
			trace_id: 1,
			purpose: "counterexample",
			rule_name: info.cx_rule,
			states: info.cx_states,
			trace: info.cx_trace,
			same: info.same,
			show_state: info.show_state,
			show_event: info.show_event,
			state_fields: info.state_fields,
		})
	}
	for w in goal_plan.witnesses {
		emit_symbolic_trace!({
			trace_id: w.trace_id,
			purpose: "goal_witness",
			rule_name: w.name,
			states: w.states,
			trace: w.trace,
			same: info.same,
			show_state: info.show_state,
			show_event: info.show_event,
			state_fields: info.state_fields,
		})
	}
	for rule in info.rules {
		(kind, name, role) = rule_meta(rule)
		is_blamed = match info.blamed_rule {
			Some(target) => target == name
			None => Bool.False
		}
		(verdict, hit_count, trace_id) = match role {
			Assumption => ("assumption", "null", "null")
			Goal => match goal_plan.goal_statuses.get(name) {
				Ok(ReachedGoal(tid)) => ("reached", "1", tid.to_str())
				# The solver looks for a goal within a depth, never beyond it.
				Ok(UnreachedGoal) => ("unreached_bounded", "0", "null")
				Err(_) => ("unchecked", "null", "null")
			}
			Check => if is_blamed {
				(
					"violated",
					"1",
					if has_trace {
						"1"
					} else {
						"null"
					},
				)
			} else {
				(info.rule_verdict, "null", "null")
			}
		}
		emit_rule_row!(name, kind, verdict, hit_count, is_blamed, trace_id)
	}
	goal_plan.status
}

# -- Zero-SAT differential cross-checking (`Machine` <-> `SymbolicMachine`) ---

CrossCheckCtx(c_state, c_event, s_state, s_event) : {
	concrete : Model.Machine(c_state, c_event),
	symbolic : Model.SymbolicMachine(s_state, s_event),
	lowered : SymbolicModel.Machine(s_state, s_event),
	bridge : Model.CrossCheckBridge(c_state, c_event, s_state, s_event),
	conc_rules : Sorted(c_state, c_event),
	sym_rules : SymbolicModel.SortedRules(s_state, s_event, Solve.Claim),
	at_rest_units : [NoAtRest, AtRestUnits(List([Unit(s_event), NonUnit]))],
}

prepare_cross_check : Model.Machine(c_state, c_event), Model.SymbolicMachine(s_state, s_event), Model.CrossCheckBridge(c_state, c_event, s_state, s_event) -> Try(CrossCheckCtx(c_state, c_event, s_state, s_event), Model.Discrepancy(c_state, c_event))
	where [s_state.Solve.Symbolic, s_event.Solve.Symbolic]
prepare_cross_check = |concrete, symbolic, bridge| {
	conc_rules = sorted(concrete.rules)
	sym_rules = Model.sort_rules(symbolic.rules)
	lowered = lower_machine(symbolic)
	match SymbolicModel.validate_domains(lowered) {
		Err(problem) => return Err(SymbolicCrashed({ context: "symbolic domain", state: concrete.init, problem }))
		Ok(_) => {}
	}

	if bridge.require_matching_rules {
		match check_rule_inventory(conc_rules, sym_rules) {
			BadInventory(d) => return Err(d)
			OkInventory => {}
		}
	}

	need_rest = !sym_rules.rest.is_empty()
	want_rest = need_rest or !conc_rules.rest.is_empty()
	at_rest_units = if !want_rest {
		NoAtRest
	} else {
		var $units = List.with_capacity(symbolic.actions.len())
		var $idx = 0
		var $usable = Bool.True
		for act in symbolic.actions {
			if act.is_unit {
				match Solve.extract_pure(act.event) {
					Ok(u) => {
						$units = $units.append(Unit(u))
					}
					Err(prob) => if need_rest {
						return Err(SymbolicCrashed({ context: "validate_at_rest", state: concrete.init, problem: SymbolicModel.map_solve_problem(prob) }))
					} else {
						$usable = Bool.False
					}
				}
			} else {
				match act.progress_witness {
					Witness(_) => {
						$units = $units.append(NonUnit)
					}
					None => if need_rest {
						return Err(SymbolicCrashed({ context: "validate_at_rest", state: concrete.init, problem: ParameterizedAtRest($idx) }))
					} else {
						$usable = Bool.False
					}
				}
			}
			$idx = $idx + 1
		}
		if $usable {
			AtRestUnits($units)
		} else {
			NoAtRest
		}
	}

	Ok({ concrete, symbolic, lowered, bridge, conc_rules, sym_rules, at_rest_units })
}

check_rule_bucket_inventory : Str, List(Held(c_sub)), List(SymbolicModel.NamedRule(s_sub, Solve.Claim)) -> [OkInventory, BadInventory(Model.Discrepancy(c_state, c_event))]
check_rule_bucket_inventory = |kind, c_list, s_list| {
	for cr in c_list {
		if !s_list.any(|sr| sr.name == cr.name) {
			return BadInventory(RuleInventoryMismatch({ side: ConcreteOnly, kind, rule: cr.name }))
		}
	}
	for sr in s_list {
		if !c_list.any(|cr| cr.name == sr.name) {
			return BadInventory(RuleInventoryMismatch({ side: SymbolicOnly, kind, rule: sr.name }))
		}
	}
	OkInventory
}

check_rule_inventory : Sorted(c_state, c_event), SymbolicModel.SortedRules(s_state, s_event, Solve.Claim) -> [OkInventory, BadInventory(Model.Discrepancy(c_state, c_event))]
check_rule_inventory = |conc, sym| {
	match check_rule_bucket_inventory("always", conc.always, sym.always) {
		BadInventory(d) => return BadInventory(d)
		OkInventory => {}
	}
	match check_rule_bucket_inventory("step_always", conc.step_always, sym.step_always) {
		BadInventory(d) => return BadInventory(d)
		OkInventory => {}
	}
	match check_rule_bucket_inventory("at_rest", conc.rest, sym.rest) {
		BadInventory(d) => return BadInventory(d)
		OkInventory => {}
	}
	match check_rule_bucket_inventory("sometimes", conc.goals, sym.goals) {
		BadInventory(d) => return BadInventory(d)
		OkInventory => {}
	}
	check_rule_bucket_inventory("step_sometimes", conc.step_goals, sym.step_goals)
}

check_state_helpers : CrossCheckCtx(c_state, c_event, s_state, s_event), c_state, s_state -> [OkCheck, BadCheck(Model.Discrepancy(c_state, c_event))]
check_state_helpers = |ctx, c_state, s_state| {
	symbolic = ctx.symbolic
	# Nonadjacent comparisons catch aliases which are invisible on each
	# transition (e.g. equality by parity on a counter).
	expected = (ctx.lowered.same)(s_state, symbolic.init)
	for got in [(symbolic.same)(s_state, symbolic.init), (symbolic.same)(symbolic.init, s_state)] {
		match got.iff(expected).eval() {
			Ok(Bool.True) => {}
			Ok(Bool.False) => return BadCheck(HelperMismatch({ helper: Same, state: c_state }))
			Err(prob) => return BadCheck(SymbolicCrashed({ context: "helper:same_init", state: c_state, problem: SymbolicModel.map_solve_problem(prob) }))
		}
	}
	match (symbolic.same)(s_state, s_state).eval() {
		Ok(Bool.True) => {}
		Ok(Bool.False) => return BadCheck(HelperMismatch({ helper: Same, state: c_state }))
		Err(prob) => return BadCheck(SymbolicCrashed({ context: "helper:same", state: c_state, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	shared = (symbolic.share)(s_state)
	match (ctx.lowered.same)(shared, s_state).eval() {
		Ok(Bool.True) => {}
		Ok(Bool.False) => return BadCheck(HelperMismatch({ helper: Share, state: c_state }))
		Err(prob) => return BadCheck(SymbolicCrashed({ context: "helper:share", state: c_state, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	chosen = (symbolic.choose)(Solve.truth(Bool.True), s_state, s_state)
	match (ctx.lowered.same)(chosen, s_state).eval() {
		Ok(Bool.True) => {}
		Ok(Bool.False) => return BadCheck(HelperMismatch({ helper: Choose, state: c_state }))
		Err(prob) => return BadCheck(SymbolicCrashed({ context: "helper:choose", state: c_state, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	OkCheck
}

check_transition_helpers : CrossCheckCtx(c_state, c_event, s_state, s_event), c_state, c_state, s_state, s_state -> [OkCheck, BadCheck(Model.Discrepancy(c_state, c_event))]
	where [c_state.is_eq : c_state, c_state -> Bool]
check_transition_helpers = |ctx, c_before, c_after, s_before, s_after| {
	symbolic = ctx.symbolic
	match check_state_helpers(ctx, c_after, s_after) {
		BadCheck(d) => return BadCheck(d)
		OkCheck => {}
	}
	ab = match (symbolic.same)(s_before, s_after).eval() {
		Ok(v) => v
		Err(prob) => return BadCheck(SymbolicCrashed({ context: "helper:same_ab", state: c_after, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	ba = match (symbolic.same)(s_after, s_before).eval() {
		Ok(v) => v
		Err(prob) => return BadCheck(SymbolicCrashed({ context: "helper:same_ba", state: c_after, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	exact = match (ctx.lowered.same)(s_before, s_after).eval() {
		Ok(v) => v
		Err(prob) => return BadCheck(SymbolicCrashed({ context: "state equality", state: c_after, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	if ab != ba or ab != exact or ab != (c_before == c_after) {
		return BadCheck(HelperMismatch({ helper: Same, state: c_after }))
	}
	choose_left = (symbolic.choose)(Solve.truth(Bool.True), s_before, s_after)
	match (ctx.lowered.same)(choose_left, s_before).eval() {
		Ok(Bool.True) => {}
		Ok(Bool.False) => return BadCheck(HelperMismatch({ helper: Choose, state: c_after }))
		Err(prob) => return BadCheck(SymbolicCrashed({ context: "helper:choose_true", state: c_after, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	choose_right = (symbolic.choose)(Solve.truth(Bool.False), s_before, s_after)
	match (ctx.lowered.same)(choose_right, s_after).eval() {
		Ok(Bool.True) => {}
		Ok(Bool.False) => return BadCheck(HelperMismatch({ helper: Choose, state: c_after }))
		Err(prob) => return BadCheck(SymbolicCrashed({ context: "helper:choose_false", state: c_after, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	OkCheck
}

check_matched_rules : Str, c_state, List(Held(c_sub)), List(SymbolicModel.NamedRule(s_sub, Solve.Claim)), c_sub, s_sub, Bool -> [OkCheck, BadCheck(Model.Discrepancy(c_state, c_event))]
check_matched_rules = |kind, c_state, c_rules, s_rules, c_sub, s_sub, check_sym_only_invariant| {
	for cr in c_rules {
		match s_rules.find_first(|sr| sr.name == cr.name) {
			Ok(sr) => {
				c_val = (cr.test)(c_sub)
				match (sr.test)(s_sub).eval() {
					Ok(s_val) => if s_val != c_val {
						return BadCheck(RuleMismatch({ kind, rule: cr.name, state: c_state, concrete: c_val, symbolic: s_val }))
					}
					Err(prob) => return BadCheck(SymbolicCrashed({ context: "${kind}:${cr.name}", state: c_state, problem: SymbolicModel.map_solve_problem(prob) }))
				}
			}
			Err(_) => {}
		}
	}
	if check_sym_only_invariant {
		for sr in s_rules {
			if !c_rules.any(|cr| cr.name == sr.name) {
				match (sr.test)(s_sub).eval() {
					Ok(Bool.True) => {}
					Ok(Bool.False) => return BadCheck(SymbolicInvariantViolated({ rule: sr.name, state: c_state }))
					Err(prob) => return BadCheck(SymbolicCrashed({ context: "${kind}:${sr.name}", state: c_state, problem: SymbolicModel.map_solve_problem(prob) }))
				}
			}
		}
	}
	OkCheck
}

check_state_rules : CrossCheckCtx(c_state, c_event, s_state, s_event), c_state, s_state -> [OkCheck, BadCheck(Model.Discrepancy(c_state, c_event))]
check_state_rules = |ctx, c_state, s_state| {
	match check_matched_rules("always", c_state, ctx.conc_rules.always, ctx.sym_rules.always, c_state, s_state, ctx.bridge.check_symbolic_only_rules) {
		BadCheck(d) => return BadCheck(d)
		OkCheck => {}
	}
	check_matched_rules("sometimes", c_state, ctx.conc_rules.goals, ctx.sym_rules.goals, c_state, s_state, Bool.False)
}

check_step_rules : CrossCheckCtx(c_state, c_event, s_state, s_event), Model.Transition(c_state, c_event), SymbolicModel.Transition(s_state, s_event) -> [OkCheck, BadCheck(Model.Discrepancy(c_state, c_event))]
check_step_rules = |ctx, c_tr, s_tr| {
	match check_matched_rules("step_always", c_tr.after, ctx.conc_rules.step_always, ctx.sym_rules.step_always, c_tr, s_tr, ctx.bridge.check_symbolic_only_rules) {
		BadCheck(d) => return BadCheck(d)
		OkCheck => {}
	}
	check_matched_rules("step_sometimes", c_tr.after, ctx.conc_rules.step_goals, ctx.sym_rules.step_goals, c_tr, s_tr, Bool.False)
}

check_event_guard : CrossCheckCtx(c_state, c_event, s_state, s_event), c_state, s_state, c_event, Bool -> [OkCheck, BadCheck(Model.Discrepancy(c_state, c_event))]
check_event_guard = |ctx, c_state, s_state, c_event, concrete_enabled| {
	idx = (ctx.bridge.action_index)(c_event)
	act = match ctx.symbolic.actions.get(idx) {
		Ok(a) => a
		Err(_) => return BadCheck(InvalidActionIndex({ state: c_state, event: c_event, index: idx, action_count: ctx.symbolic.actions.len() }))
	}
	s_ev = (ctx.bridge.lift_event)(c_event)
	domain = ctx.lowered.event_domains.get(idx) ?? crash "one domain per action"
	match (domain.member)(s_ev).eval() {
		Ok(Bool.True) => {}
		Ok(Bool.False) => if concrete_enabled {
			return BadCheck(EventOutsideDomain({ state: c_state, event: c_event, index: idx }))
		} else {
			return OkCheck
		}
		Err(prob) => return BadCheck(SymbolicCrashed({ context: "event domain", state: c_state, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	match (act.guard)(s_state, s_ev).eval() {
		Ok(symbolic_enabled) => if symbolic_enabled != concrete_enabled {
			BadCheck(GuardMismatch({ state: c_state, event: c_event, concrete_enabled, symbolic_enabled }))
		} else {
			OkCheck
		}
		Err(prob) => BadCheck(SymbolicCrashed({ context: "guard:${idx.to_str()}", state: c_state, problem: SymbolicModel.map_solve_problem(prob) }))
	}
}

check_state_guards_and_rest : CrossCheckCtx(c_state, c_event, s_state, s_event), c_state, s_state, List(c_event) -> [OkCheck, BadCheck(Model.Discrepancy(c_state, c_event))]
	where [c_state.is_eq : c_state, c_state -> Bool, c_event.is_eq : c_event, c_event -> Bool]
check_state_guards_and_rest = |ctx, c_state, s_state, enabled| {
	for ev in enabled {
		match check_event_guard(ctx, c_state, s_state, ev, Bool.True) {
			BadCheck(d) => return BadCheck(d)
			OkCheck => {}
		}
	}
	probed = (ctx.bridge.probe_events)(c_state)
	for ev in probed {
		if !list_contains(enabled, ev) {
			match check_event_guard(ctx, c_state, s_state, ev, Bool.False) {
				BadCheck(d) => return BadCheck(d)
				OkCheck => {}
			}
		}
	}
	match ctx.at_rest_units {
		NoAtRest => OkCheck
		AtRestUnits(units) => {
			conc_at_rest = enabled.all(|ev| (ctx.concrete.step)(c_state, ev) == c_state)
			sym_at_rest = match SymbolicModel.at_rest_claim(ctx.lowered, units, s_state).eval() {
				Ok(v) => v
				Err(prob) => return BadCheck(SymbolicCrashed({ context: "at_rest", state: c_state, problem: SymbolicModel.map_solve_problem(prob) }))
			}
			if sym_at_rest != conc_at_rest {
				return BadCheck(AtRestMismatch({ state: c_state, concrete_at_rest: conc_at_rest, symbolic_at_rest: sym_at_rest }))
			}
			if conc_at_rest {
				check_matched_rules("at_rest", c_state, ctx.conc_rules.rest, ctx.sym_rules.rest, c_state, s_state, ctx.bridge.check_symbolic_only_rules)
			} else {
				OkCheck
			}
		}
	}
}

check_init_state : CrossCheckCtx(c_state, c_event, s_state, s_event) -> [OkInit(s_state), BadInit(Model.Discrepancy(c_state, c_event))]
check_init_state = |ctx| {
	c_init = ctx.concrete.init
	s_init_lifted = (ctx.bridge.lift_state)(c_init)
	match (ctx.lowered.state_domain.member)(s_init_lifted).eval() {
		Ok(Bool.True) => {}
		Ok(Bool.False) => return BadInit(StateOutsideDomain({ state: c_init }))
		Err(prob) => return BadInit(SymbolicCrashed({ context: "initial state domain", state: c_init, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	if ctx.bridge.check_helpers {
		match check_state_helpers(ctx, c_init, ctx.symbolic.init) {
			BadCheck(d) => return BadInit(d)
			OkCheck => {}
		}
		match check_state_helpers(ctx, c_init, s_init_lifted) {
			BadCheck(d) => return BadInit(d)
			OkCheck => {}
		}
	}
	match (ctx.lowered.same)(s_init_lifted, ctx.symbolic.init).eval() {
		Ok(Bool.True) => {}
		Ok(Bool.False) => return BadInit(InitMismatch({ concrete: c_init }))
		Err(prob) => return BadInit(SymbolicCrashed({ context: "init", state: c_init, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	match check_state_rules(ctx, c_init, s_init_lifted) {
		BadCheck(d) => return BadInit(d)
		OkCheck => {}
	}
	OkInit(s_init_lifted)
}

check_transition_step : CrossCheckCtx(c_state, c_event, s_state, s_event), c_state, s_state, c_event -> [OkStep({ c_after : c_state, s_after : s_state }), BadStep(Model.Discrepancy(c_state, c_event))]
	where [c_state.is_eq : c_state, c_state -> Bool]
check_transition_step = |ctx, c_before, s_before, c_ev| {
	idx = (ctx.bridge.action_index)(c_ev)
	act = match ctx.symbolic.actions.get(idx) {
		Ok(a) => a
		Err(_) => return BadStep(InvalidActionIndex({ state: c_before, event: c_ev, index: idx, action_count: ctx.symbolic.actions.len() }))
	}
	s_ev = (ctx.bridge.lift_event)(c_ev)
	c_after = (ctx.concrete.step)(c_before, c_ev)
	s_after_lifted = (ctx.bridge.lift_state)(c_after)
	s_after_step = (act.step)(s_before, s_ev)
	match (ctx.lowered.state_domain.member)(s_after_lifted).eval() {
		Ok(Bool.True) => {}
		Ok(Bool.False) => return BadStep(StateOutsideDomain({ state: c_after }))
		Err(prob) => return BadStep(SymbolicCrashed({ context: "state domain", state: c_after, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	match (ctx.lowered.state_domain.member)(s_after_step).eval() {
		Ok(Bool.True) => {}
		Ok(Bool.False) => return BadStep(StepMismatch({ state: c_before, event: c_ev, concrete_after: c_after }))
		Err(prob) => return BadStep(SymbolicCrashed({ context: "step:${idx.to_str()}", state: c_before, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	match (ctx.lowered.same)(s_after_lifted, s_after_step).eval() {
		Ok(Bool.True) => {}
		Ok(Bool.False) => return BadStep(StepMismatch({ state: c_before, event: c_ev, concrete_after: c_after }))
		Err(prob) => return BadStep(SymbolicCrashed({ context: "step:${idx.to_str()}", state: c_before, problem: SymbolicModel.map_solve_problem(prob) }))
	}
	if ctx.bridge.check_helpers {
		match check_transition_helpers(ctx, c_before, c_after, s_before, s_after_lifted) {
			BadCheck(d) => return BadStep(d)
			OkCheck => {}
		}
	}
	match check_state_rules(ctx, c_after, s_after_lifted) {
		BadCheck(d) => return BadStep(d)
		OkCheck => {}
	}
	match check_step_rules(ctx, { before: c_before, event: c_ev, after: c_after }, { before: s_before, event: s_ev, after: s_after_lifted }) {
		BadCheck(d) => return BadStep(d)
		OkCheck => {}
	}
	OkStep({ c_after, s_after: s_after_lifted })
}

run_cross_check_trace : Model.Machine(c_state, c_event), Model.SymbolicMachine(s_state, s_event), Model.CrossCheckBridge(c_state, c_event, s_state, s_event), List(c_event) -> Model.CrossCheckVerdict(c_state, c_event)
	where [s_state.Solve.Symbolic, s_event.Solve.Symbolic, c_state.is_eq : c_state, c_state -> Bool, c_event.is_eq : c_event, c_event -> Bool]
run_cross_check_trace = |concrete, symbolic, bridge, trace| {
	ctx = match prepare_cross_check(concrete, symbolic, bridge) {
		Ok(c) => c
		Err(discrepancy) => return Disagreed({ trace: [], discrepancy })
	}
	var $c_state = concrete.init
	var $s_state = match check_init_state(ctx) {
		OkInit(s) => s
		BadInit(discrepancy) => return Disagreed({ trace: [], discrepancy })
	}
	var $taken = []
	var $idx = 0.U64
	for ev in trace {
		enabled = (concrete.enabled)($c_state)
		match check_state_guards_and_rest(ctx, $c_state, $s_state, enabled) {
			BadCheck(discrepancy) => return Disagreed({ trace: $taken, discrepancy })
			OkCheck => {}
		}
		if !list_contains(enabled, ev) {
			# Still check that symbolic guard agrees this event is disabled before reporting Disabled.
			match check_event_guard(ctx, $c_state, $s_state, ev, Bool.False) {
				BadCheck(discrepancy) => return Disagreed({ trace: $taken, discrepancy })
				OkCheck => return Disabled({ at: $idx, trace: $taken })
			}
		}
		match check_transition_step(ctx, $c_state, $s_state, ev) {
			BadStep(discrepancy) => return Disagreed({ trace: $taken.append(ev), discrepancy })
			OkStep({ c_after, s_after }) => {
				$c_state = c_after
				$s_state = s_after
				$taken = $taken.append(ev)
				$idx = $idx + 1
			}
		}
	}
	final_enabled = (concrete.enabled)($c_state)
	match check_state_guards_and_rest(ctx, $c_state, $s_state, final_enabled) {
		BadCheck(discrepancy) => return Disagreed({ trace: $taken, discrepancy })
		OkCheck => {}
	}
	Agreed({ states: $taken.len() + 1, steps: $taken.len(), extent: Trace })
}

run_cross_check_walk : Model.Machine(c_state, c_event), Model.SymbolicMachine(s_state, s_event), Model.CrossCheckBridge(c_state, c_event, s_state, s_event), List(U8) -> { verdict : Model.CrossCheckVerdict(c_state, c_event), widest : U64 }
	where [s_state.Solve.Symbolic, s_event.Solve.Symbolic, c_state.is_eq : c_state, c_state -> Bool, c_event.is_eq : c_event, c_event -> Bool]
run_cross_check_walk = |concrete, symbolic, bridge, bytes| {
	var $widest = 0.U64
	ctx = match prepare_cross_check(concrete, symbolic, bridge) {
		Ok(c) => c
		Err(discrepancy) => return { verdict: Disagreed({ trace: [], discrepancy }), widest: $widest }
	}
	var $c_state = concrete.init
	var $s_state = match check_init_state(ctx) {
		OkInit(s) => s
		BadInit(discrepancy) => return { verdict: Disagreed({ trace: [], discrepancy }), widest: $widest }
	}
	var $taken = []
	for byte in bytes {
		enabled = (concrete.enabled)($c_state)
		match check_state_guards_and_rest(ctx, $c_state, $s_state, enabled) {
			BadCheck(discrepancy) => return { verdict: Disagreed({ trace: $taken, discrepancy }), widest: $widest }
			OkCheck => {}
		}
		if enabled.is_empty() {
			break
		}
		$widest = U64.max($widest, enabled.len())
		ev = match enabled.get(byte.to_u64() % enabled.len()) {
			Ok(chosen) => chosen
			Err(_) => {
				break
			}
		}
		match check_transition_step(ctx, $c_state, $s_state, ev) {
			BadStep(discrepancy) => return { verdict: Disagreed({ trace: $taken.append(ev), discrepancy }), widest: $widest }
			OkStep({ c_after, s_after }) => {
				$c_state = c_after
				$s_state = s_after
				$taken = $taken.append(ev)
			}
		}
	}
	final_enabled = (concrete.enabled)($c_state)
	match check_state_guards_and_rest(ctx, $c_state, $s_state, final_enabled) {
		BadCheck(discrepancy) => return { verdict: Disagreed({ trace: $taken, discrepancy }), widest: $widest }
		OkCheck => {}
	}
	{ verdict: Agreed({ states: $taken.len() + 1, steps: $taken.len(), extent: Trace }), widest: $widest }
}

run_cross_check_applied : Model.Machine(c_state, c_event), Model.SymbolicMachine(s_state, s_event), Model.CrossCheckBridge(c_state, c_event, s_state, s_event), List(c_event) -> Model.CrossCheckVerdict(c_state, c_event)
	where [s_state.Solve.Symbolic, s_event.Solve.Symbolic, c_state.is_eq : c_state, c_state -> Bool, c_event.is_eq : c_event, c_event -> Bool]
run_cross_check_applied = |concrete, symbolic, bridge, events| {
	ctx = match prepare_cross_check(concrete, symbolic, bridge) {
		Ok(c) => c
		Err(discrepancy) => return Disagreed({ trace: [], discrepancy })
	}
	var $c_state = concrete.init
	var $s_state = match check_init_state(ctx) {
		OkInit(s) => s
		BadInit(discrepancy) => return Disagreed({ trace: [], discrepancy })
	}
	var $taken = []
	for ev in events {
		enabled = (concrete.enabled)($c_state)
		match check_state_guards_and_rest(ctx, $c_state, $s_state, enabled) {
			BadCheck(discrepancy) => return Disagreed({ trace: $taken, discrepancy })
			OkCheck => {}
		}
		listed = list_contains(enabled, ev)
		match check_event_guard(ctx, $c_state, $s_state, ev, listed) {
			BadCheck(discrepancy) => return Disagreed({ trace: $taken, discrepancy })
			OkCheck => {}
		}
		if listed {
			match check_transition_step(ctx, $c_state, $s_state, ev) {
				BadStep(discrepancy) => return Disagreed({ trace: $taken.append(ev), discrepancy })
				OkStep({ c_after, s_after }) => {
					$c_state = c_after
					$s_state = s_after
					$taken = $taken.append(ev)
				}
			}
		}
	}
	final_enabled = (concrete.enabled)($c_state)
	match check_state_guards_and_rest(ctx, $c_state, $s_state, final_enabled) {
		BadCheck(discrepancy) => return Disagreed({ trace: $taken, discrepancy })
		OkCheck => {}
	}
	Agreed({ states: $taken.len() + 1, steps: $taken.len(), extent: Trace })
}

# A disabled probe may lift to a different event tag. Only count it as
# coverage when it belongs to the indicated action's domain.
covers_unit_actions : CrossCheckCtx(c_state, c_event, s_state, s_event), c_state, List(c_event) -> Bool
covers_unit_actions = |ctx, state, enabled| {
	events = enabled.concat((ctx.bridge.probe_events)(state))
	var $idx = 0.U64
	for domain in ctx.lowered.event_domains {
		idx = $idx
		if !events.any(|e| (ctx.bridge.action_index)(e) == idx and (domain.member)((ctx.bridge.lift_event)(e)).eval() == Ok(Bool.True)) {
			return Bool.False
		}
		$idx = $idx + 1
	}
	Bool.True
}

run_cross_check_explore : Model.CrossCheckExploreConfig(c_state, c_event, s_state, s_event, key) -> Model.CrossCheckVerdict(c_state, c_event)
	where [s_state.Solve.Symbolic, s_event.Solve.Symbolic, c_state.is_eq : c_state, c_state -> Bool, c_event.is_eq : c_event, c_event -> Bool, key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
run_cross_check_explore = |config| {
	ctx = match prepare_cross_check(config.concrete, config.symbolic, config.bridge) {
		Ok(c) => c
		Err(discrepancy) => return Disagreed({ trace: [], discrepancy })
	}
	s_init = match check_init_state(ctx) {
		OkInit(s) => s
		BadInit(discrepancy) => return Disagreed({ trace: [], discrepancy })
	}
	var $seen = Dict.empty().insert((config.key)(config.concrete.init), config.concrete.init)
	var $probed = config.symbolic.actions.any(|a| !a.is_unit)
	var $frontier = [{ c_state: config.concrete.init, s_state: s_init, trace: [] }]
	var $level = 0.U64
	var $steps = 0.U64
	var $budget_stopped = Bool.False

	while !$frontier.is_empty() and $level < config.depth {
		var $next = []
		for node in $frontier {
			enabled = (config.concrete.enabled)(node.c_state)
			if !$probed and !covers_unit_actions(ctx, node.c_state, enabled) {
				$probed = Bool.True
			}
			match check_state_guards_and_rest(ctx, node.c_state, node.s_state, enabled) {
				BadCheck(discrepancy) => return Disagreed({ trace: node.trace, discrepancy })
				OkCheck => {}
			}
			for ev in enabled {
				next_trace = node.trace.append(ev)
				match check_transition_step(ctx, node.c_state, node.s_state, ev) {
					BadStep(discrepancy) => return Disagreed({ trace: next_trace, discrepancy })
					OkStep({ c_after, s_after }) => {
						$steps = $steps + 1
						k = (config.key)(c_after)
						if $seen.contains(k) {
							if ($seen.get(k) ?? c_after) != c_after {
								$probed = Bool.True
							}
						} else {
							if $seen.len() >= config.max_states {
								$budget_stopped = Bool.True
							} else {
								$seen = $seen.insert(k, c_after)
								$next = $next.append({ c_state: c_after, s_state: s_after, trace: next_trace })
							}
						}
					}
				}
			}
		}
		if $budget_stopped {
			break
		}
		$frontier = $next
		$level = $level + 1
	}

	# Check guards and at_rest on any remaining frontier states at the depth cutoff
	# (including `init` when `config.depth == 0`).
	if !$budget_stopped {
		for node in $frontier {
			enabled = (config.concrete.enabled)(node.c_state)
			if !$probed and !covers_unit_actions(ctx, node.c_state, enabled) {
				$probed = Bool.True
			}
			match check_state_guards_and_rest(ctx, node.c_state, node.s_state, enabled) {
				BadCheck(discrepancy) => return Disagreed({ trace: node.trace, discrepancy })
				OkCheck => {}
			}
		}
	}

	extent = if $budget_stopped or !$frontier.is_empty() {
		Bounded
	} else if $probed {
		Probed
	} else {
		Exhausted
	}
	Agreed({ states: $seen.len(), steps: $steps, extent })
}

# -- Symbolic telemetry planning unit tests ----------------------------------

## `symbolic_problem_verdicts` maps `InvalidProof` and `Disagreement` directly
## to platform-defect verdicts instead of generic `"Problem"` / `"Error"`.
expect {
	actual =
		\\invalid_proof: ${Str.inspect(symbolic_problem_verdicts(InvalidProof(7)))}
		\\disagreement: ${Str.inspect(symbolic_problem_verdicts(Disagreement))}
		\\other: ${Str.inspect(symbolic_problem_verdicts(Malformed))}

	expected =
		\\invalid_proof: { claim_verdict: "InvalidProof", run_verdict: "InvalidProof" }
		\\disagreement: { claim_verdict: "Disagreement", run_verdict: "Disagreement" }
		\\other: { claim_verdict: "Problem", run_verdict: "Error" }

	actual == expected
}

## `plan_symbolic_goals` emits `symbolic_goals_unchecked` caveat when `Ignore`
## is used with declared goals, allocates witness trace IDs starting at 2 when
## reached, and downgrades exit status to 1 (`inconclusive`) when any goal is
## `Unreached` or `GaveUp`.
expect {
	unchecked = plan_symbolic_goals({
		base_verdict: "Proved",
		base_status: 0,
		safety_held: Bool.True,
		check_goals: Ignore,
		goal_count: 2,
		goals: [],
	})
	reached_all = plan_symbolic_goals({
		base_verdict: "Proved",
		base_status: 0,
		safety_held: Bool.True,
		check_goals: CheckWithin(4),
		goal_count: 1,
		goals: [{ name: "g1", verdict: Reached({ depth: 1, trace: ["e"], states: [0, 1] }) }],
	})
	unreached = plan_symbolic_goals({
		base_verdict: "Holds",
		base_status: 4,
		safety_held: Bool.True,
		check_goals: CheckWithin(4),
		goal_count: 2,
		goals: [
			{ name: "g1", verdict: Reached({ depth: 1, trace: ["e"], states: [0, 1] }) },
			{ name: "g2", verdict: Unreached({ depth: 4 }) },
		],
	})
	gave_up = plan_symbolic_goals({
		base_verdict: "Proved",
		base_status: 0,
		safety_held: Bool.True,
		check_goals: CheckWithin(4),
		goal_count: 1,
		goals: [{ name: "g1", verdict: GaveUp({ depth: 2, effort: { conflicts: 5, decisions: 5, propagations: 5, restarts: 0 } }) }],
	})
	actual =
		\\unchecked: ${unchecked.verdict}/${unchecked.status.to_str()}/${Str.inspect(unchecked.unchecked_goals_note)}
		\\reached: ${reached_all.verdict}/${reached_all.status.to_str()}/${Str.inspect(reached_all.goal_statuses.get("g1"))}
		\\unreached: ${unreached.verdict}/${unreached.status.to_str()}/${Str.inspect(unreached.goal_statuses.get("g2"))}
		\\gave_up: ${gave_up.verdict}/${gave_up.status.to_str()}
		\\cert_override: ${Str.inspect(effective_symbolic_certify(Off, Forced))}/${Str.inspect(effective_symbolic_certify(Auto, Default))}

	expected =
		\\unchecked: Proved/0/UncheckedGoals(2)
		\\reached: Proved/0/Ok(ReachedGoal(2))
		\\unreached: Unreached/1/Ok(UnreachedGoal)
		\\gave_up: GaveUp/1
		\\cert_override: Always/Auto

	actual == expected
}

# -- Crash-snapshot (`MSNP`) & step_target attribution unit tests ------------

expect cap_utf8_bytes("A€B", 4) == "A€".to_utf8()
expect cap_utf8_bytes("A€", 3) == "A".to_utf8()
expect cap_utf8_bytes("A€", 2) == "A".to_utf8()
expect cap_utf8_bytes("A€", 1) == "A".to_utf8()
expect cap_utf8_bytes("€A", 2) == []

expect {
	encoded = msnp_bytes(2, 0x01020304, "st", "ev", "e0\ne1")
	expected = [
		77,
		83,
		78,
		80,
		2,
		0x04,
		0x03,
		0x02,
		0x01,
		2,
		0,
		0,
		0,
		2,
		0,
		0,
		0,
		5,
		0,
		0,
		0,
		115,
		116,
		101,
		118,
		101,
		48,
		10,
		101,
		49,
	]
	encoded == expected
}

expect {
	over_state = Str.repeat("x", 9000)
	over_event = Str.repeat("y", 1500)
	over_trace = Str.repeat("z", 55000)
	encoded = msnp_bytes(4, 7, over_state, over_event, over_trace)
	encoded.len() == 21 + msnp_state_cap + msnp_event_cap + msnp_trace_cap
}

expect {
	two_rules : Model.Machine(U64, [Up])
	two_rules = {
		init: 0,
		enabled: |_| [Up],
		step: |n, _| n + 1,
		rules: [
			Model.sometimes("g", |n| n == 1),
			Model.always("first", |n| n < 10),
			Model.always("second", |n| n % 2 == 0),
			Model.at_rest("no stall", |n| n == 0),
		],
	}
	r0 = step_report(two_rules, 11)
	r1 = step_report(two_rules, 3)
	r_broken = step_report(two_rules, 8)
	stall_machine : Model.Machine(U64, [Up])
	stall_machine = {
		init: 0,
		enabled: |_| [],
		step: |n, _| n,
		rules: [Model.always("first", |n| n < 10), Model.at_rest("no stall", |n| n == 0)],
	}
	r_stuck = step_report(stall_machine, 4)
	r0.outside_index == 0
		and r1.outside_index == 1
		and r_broken.verdict == Broken({ rule: "second", event: Up })
		and r_broken.after == Some(9)
		and r_stuck.verdict == Stuck({ rule: "no stall" })
		and r_stuck.after == None
}
