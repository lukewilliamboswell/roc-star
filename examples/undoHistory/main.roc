app [target] { star: platform "../../platform/main.roc" }

# Check the undo and redo of a text editor against every short session.
#
# Undo bugs need a sequence: type, undo, type something else. No single call
# goes wrong, so a test of each function passes. A model lists what a user can
# do at each moment, tries every sequence, and reports the shortest one that
# breaks a rule.
#
# Run these from this directory:
#
#     roc test main.roc            search every short session
#     roc build --fuzz main.roc
#     ./main run --time=10         try long, random sessions too
#
# To see it catch a bug, open History.roc and make `edit` keep the old redo
# list: write `future: history.future` where it says `future: []`. `roc test`
# then names the broken rule and the shortest session that breaks it:
#
#     Violated({ rule: "Redo is lit when there is an undo to take back", trace: [Type("a"), Undo, Type("a")] })
#
# To check your own code, put your module in `State` beside the simplest
# correct version of it that you can write, list your own events, and say in
# `rules` what must always hold.

import star.Model
import History

## Everything a user can do.
Event : [Type(Str), Undo, Redo]

## The real history, beside the simplest description of what it should do: a
## list of every version, and which one is on screen. The simple version wastes
## memory and is hard to get wrong, which is what you want from the thing you
## compare with.
State : { history : History.T, versions : List(Str), at : U64 }

start : State
start = { history: History.new(""), versions: [""], at: 0 }

## Do the same event to both sides.
step : State, Event -> State
step = |{ history, versions, at }, event| match event {
	# Typing drops the versions after this one: there is no way back to them.
	Type(text) => { history: History.edit(history, text), versions: versions.take_first(at + 1).append(text), at: at + 1 }
	Undo => { history: History.undo(history), versions, at: if (at > 0) at - 1 else 0 }
	Redo => { history: History.redo(history), versions, at: if (at + 1 < versions.len()) at + 1 else at }
}

machine : Model.Machine(State, Event)
machine = {
	init: start,
	# What a user may do next. The search tries everything listed here, so
	# keep the world small: two texts to type, and at most three edits deep.
	enabled: |state| if (state.at < 3) [Type("a"), Type("b"), Undo, Redo] else [Undo, Redo],
	step,
	rules: [
		# These must hold after every step of every session.
		Model.always("the editor shows the right version", |state| Ok(state.history.text) == state.versions.get(state.at)),
		Model.always("Undo is lit when there is an edit to undo", |state| History.can_undo(state.history) == (state.at > 0)),
		Model.always("Redo is lit when there is an undo to take back", |state| History.can_redo(state.history) == (state.at + 1 < state.versions.len())),
		# At least one session must do this. If none did, the rules above
		# would hold only because nothing had put them to the test.
		Model.step_sometimes("typing after an undo", |{ before, event, after: _ }| History.can_redo(before.history) and event == Type("b")),
	],
}

## Try every session of the small world. `Exhausted` means that the search ran
## out of new states, so no longer session can break a rule either. Anything
## else crashes, so that `roc test` prints the rule and the session.
expect match Model.check(machine, { depth: 20 }).verdict {
	Holds(Exhausted) => Bool.True
	broken => crash Str.inspect(broken)
}

## The same machine as a target for `check`, `run` and `suite`. Its sessions
## can be hundreds of events long, which no search could try one by one. The
## example is the session that most often goes wrong, tried first on every run.
target = Model.walk_target({
	name: "undo-history",
	machine,
	examples: [Model.walk_example(machine, { name: "type, undo, type, redo", revision: "1", trace: [Type("a"), Undo, Type("b"), Redo] })],
})
