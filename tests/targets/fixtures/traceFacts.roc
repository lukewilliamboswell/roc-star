app [target] { star: platform "../../../platform/main.roc" }

# Trace targets for `scripts/test_models.roc`, which gives them queries over
# `examples/cartTrace/capture.sqlite`: 28 records, of which 18 begin or end
# one of nine turns. The queries of the link targets make up their own rows.

import star.Fuzz
import star.Model
import star.Star
import star.Target
import "lostMessage.recording" as lost_message : List(U8)

Event : [Begin, End]

Row : { seq : U64, phase : Str }

## The state is how many turns are open: a turn never begins inside another.
turns : Model.Machine(U64, Event)
turns = {
	init: 0,
	enabled: |open| if (open == 0) [Begin] else [End],
	step: |open, event| match event {
		Begin => open + 1
		End => if (open == 0) 0 else open - 1
	},
	rules: [
		Model.always("one turn at a time", |open| open <= 1),
		Model.step_sometimes("a turn ends", |{ before: _, event, after: _ }| event == End),
	],
}

decode : { meta : Dict(Str, Str), rows : List(Row) } -> Try(List(Event), Str)
decode = |{ meta: _, rows }| Model.map_rows(
	rows,
	|row| match row.phase {
		"begin" => Ok(Begin)
		"end" => Ok(End)
		other => Err("unknown phase ${other}")
	},
)

## A link that holds one message at a time and may lose it. The recorder sees
## what is sent and what arrives, and never a loss.
LinkEvent : [Send(U64), Deliver(U64), Lose]

LinkState : { held : List(U64), delivered : List(U64) }

LinkRow : { seq : U64, name : Str, id : U64 }

link : Model.Machine(LinkState, LinkEvent)
link = {
	init: { held: [], delivered: [] },
	enabled: |_| [],
	step: |state, event| match event {
		Send(id) => { ..state, held: state.held.append(id) }
		Deliver(id) => { held: [], delivered: state.delivered.append(id) }
		Lose => { ..state, held: [] }
	},
	rules: [
		Model.always("a message is delivered once", |state| state.delivered.all(|id| state.delivered.count_if(|one| one == id) == 1)),
		Model.sometimes("a message is delivered", |state| !state.delivered.is_empty()),
	],
}

losses : Model.Hidden(LinkState, LinkEvent)
losses = Model.hidden_steps({ events: |state| if (state.held.is_empty()) [] else [Lose] })

## Hidden sends of ever new messages: no search of them ends.
endless : Model.Hidden(LinkState, LinkEvent)
endless = Model.hidden_steps({ events: |state| [Send(state.held.len() + 100)] })

## The run in `lostMessage.recording`: message 1 is sent, sent again and
## delivered.
lost : List(Fuzz.Example(List(U8)))
lost = [Fuzz.saved({ name: "a lost message", revision: "1", bytes: lost_message })]

link_target : Str, Model.Hidden(LinkState, LinkEvent), List(Fuzz.Example(List(U8))) -> Target
link_target = |name, hidden, examples| Model.trace_target({
	name,
	machine: link,
	needs: [],
	decode: |{ meta: _, rows }| Model.map_rows(
		rows,
		|row| match row.name {
			"send" => Ok(Send(row.id))
			"deliver" => Ok(Deliver(row.id))
			other => Err("unknown record ${other}")
		},
	),
	allows: |state, event| match event {
		Send(_) => if (state.held.is_empty()) Ok({}) else Err("the link is full")
		Deliver(id) => if (state.held.contains(id)) Ok({}) else Err("the link does not hold ${id.to_str()}")
		Lose => Err("a loss is never recorded")
	},
	finished: |state| state.held.is_empty(),
	hidden,
	examples,
})

target = Star.suite([
	link_target("link", AllRecorded, []),
	link_target("lossy-link", losses, lost),
	link_target("endless-link", endless, lost),
	Model.trace_target({
		name: "turns",
		machine: turns,
		needs: [],
		decode,
		allows: |_, _| Ok({}),
		finished: |_| Bool.True,
	}),
	Model.trace_target_from_snapshot({
		name: "turns-from-row-1",
		machine: turns,
		needs: [],
		sync_from_snapshot: |row| if (row.phase == "begin") Ok(1) else Ok(0),
		decode,
		allows: |_, _| Ok({}),
		finished: |_| Bool.True,
		examples: [],
	}),
])
