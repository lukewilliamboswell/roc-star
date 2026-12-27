import layout.Geom
import layout.Layered
import Chart
import ChartFrame
import Decode
import Fmt

## The abstract state graph of a model: states as boxes, in rows by the order
## they are reached, joined by the events that lead between them.
DrawStateGraph := [].{

	## Most states and transitions drawn. A graph of this size takes about
	## 0.8 seconds to lay out in the browser, during which the page does not
	## respond. The time grows with the number of transitions: 100 states with
	## 293 took 1.3 seconds and 250 states with 743 took 4.
	max_states = 60.U64
	max_edges = 180.U64

	Kind : [Start, AtRest, Stranded, Broken, Other]
	State : { id : Str, title : Str, depth : U64, kind : DrawStateGraph.Kind }

	## Whether an edge goes back towards the start states. The layout is given
	## such an edge turned around, so the states stay in the order the search
	## reached them, and its route is turned back when it is drawn.
	returns : List(DrawStateGraph.State), U64, U64 -> Bool
	returns = |nodes, from, to| {
		depth = |i| nodes.get(i).map_ok(|n| n.depth) ?? 0
		depth(to) < depth(from) or (depth(to) == depth(from) and to < from)
	}

	state : Decode.Row, Str -> DrawStateGraph.State
	state = |edge, side| {
		is = |key| Decode.text(edge, key) == "1"
		here = |key| is("${side}_${key}") or (side == "to" and is(key))
		{
			id: Decode.text(edge, "${side}_state_id"),
			title: Decode.text(edge, "${side}_label"),
			depth: Decode.uint(edge, "${side}_depth"),
			kind: if here("is_stranded_scc") {
				Stranded
			} else if here("is_at_rest") {
				AtRest
			} else if Decode.uint(edge, "${side}_depth") == 0 or is("${side}_is_init") or (side == "from" and is("is_init")) {
				Start
			} else {
				Other
			},
		}
	}

	## Each state once, in the order the rows name them. Marks are gathered
	## from every row, since a row marks only one of its ends.
	states : List(Decode.Row) -> List(DrawStateGraph.State)
	states = |edges| {
		sides = edges.fold([], |out, e| out.append(DrawStateGraph.state(e, "from")).append(DrawStateGraph.state(e, "to"))).drop_if(|s| s.id.is_empty())
		rank = |kind| match kind {
			Broken => 4.U64
			Stranded => 3
			AtRest => 2
			Start => 1
			Other => 0
		}
		kinds = sides.fold(
			Dict.empty(),
			|held, s| if rank(s.kind) >= rank(held.get(s.id) ?? Other) {
				held.insert(s.id, s.kind)
			} else {
				held
			},
		)
		sides.fold(
			{ seen: Set.empty(), out: [] },
			|held, s| if held.seen.contains(s.id) {
				held
			} else {
				{ seen: held.seen.insert(s.id), out: held.out.append({ ..s, kind: kinds.get(s.id) ?? s.kind }) }
			},
		).out
	}

	## The fields of a record shown as `{ a: 1, b: [2, 3] }`, or none when the
	## text is not one. Commas inside brackets and quotes do not split.
	fields : Str -> List({ name : Str, text : Str })
	fields = |title| {
		if !title.starts_with("{ ") or !title.ends_with(" }") {
			return []
		}
		inner = title.drop_prefix("{ ").drop_suffix(" }").to_utf8()
		cut = inner.fold(
			{ parts: [], now: [], depth: 0.U64, quoted: False, escaped: False },
			|s, b|
				if s.quoted {
					{ ..s, now: s.now.append(b), quoted: s.escaped or b != '"', escaped: !s.escaped and b == '\\' }
				} else if b == ',' and s.depth == 0 {
					{ ..s, parts: s.parts.append(s.now), now: [] }
				} else {
					depth = if ['(', '[', '{'].contains(b) {
						s.depth + 1
					} else if [')', ']', '}'].contains(b) {
						s.depth.max(1) - 1
					} else {
						s.depth
					}
					{ ..s, now: s.now.append(b), depth, quoted: b == '"' }
				},
		)
		cut.parts.append(cut.now).map(|bytes| Str.from_utf8_lossy(bytes).trim()).map(
			|text| match text.split_first(": ") {
				Ok({ before, .. }) => { name: before, text }
				Err(_) => { name: "", text }
			},
		)
	}

	Named : { lines : List(List(Str)), key : List((Str, Str)) }

	## What each box says. States that are the same record show only the
	## fields that differ, one to a line. Text too long for a box is replaced
	## by a number, with the full text in the key.
	naming : List(Str) -> DrawStateGraph.Named
	naming = |titles| {
		records = titles.map(DrawStateGraph.fields)
		names = (records.first() ?? []).map(|f| f.name)
		alike = titles.len() > 1 and !names.is_empty() and !names.contains("") and records.all(|r| r.map(|f| f.name) == names)
		varies = names.map_with_index(
			|_, i| {
				texts = records.map(|r| r.get(i).map_ok(|f| f.text) ?? "")
				Set.from_list(texts).len() > 1
			},
		)
		kept = |r, wanted| r.map_with_index(|f, i| { f, i }).keep_if(|e| (varies.get(e.i) ?? True) == wanted).map(|e| e.f.text)
		lines = if alike {
			records.map(|r| kept(r, True))
		} else {
			titles.map(|t| [t])
		}
		same = if alike {
			kept(records.first() ?? [], False)
		} else {
			[]
		}
		fits = lines.all(|ls| ls.len() > 0 and ls.len() <= 5 and ls.all(|l| l.count_utf8_bytes() <= 30))
		if fits {
			{
				lines,
				key: if same.is_empty() {
					[]
				} else {
					[("Every state", Str.join_with(same, ", "))]
				},
			}
		} else {
			{ lines: titles.map_with_index(|_, i| [(i + 1).to_str()]), key: titles.map_with_index(|t, i| ((i + 1).to_str(), t)) }
		}
	}

	points : Geom.Route -> List((F64, F64))
	points = |route| match route {
		Line(a, b) => [(a.x, 0 - a.y), (b.x, 0 - b.y)]
		Polyline(ps) => ps.map(|p| (p.x, 0 - p.y))
		Curves(cs) => cs.fold(
			[],
			|out, c| if out.is_empty() {
				[(c.from.x, 0 - c.from.y), (c.to.x, 0 - c.to.y)]
			} else {
				out.append((c.to.x, 0 - c.to.y))
			},
		)
	}

	style : DrawStateGraph.Kind -> { label : Str, fill : Str, line : Str, width : F64, dash : Str }
	style = |kind| match kind {
		Broken => { label: "Breaks here", fill: "color-mix(in srgb, var(--bad) 24%, var(--panel))", line: "var(--bad)", width: 4, dash: "" }
		Start => { label: "Start", fill: "var(--info-bg)", line: "var(--c0)", width: 3, dash: "" }
		AtRest => { label: "No further events", fill: "var(--ok-bg)", line: "var(--ok)", width: 2, dash: "7 3" }
		Stranded => { label: "Cannot get out", fill: "var(--warn-bg)", line: "var(--warnc)", width: 2, dash: "2 3" }
		Other => { label: "State", fill: "var(--panel)", line: "var(--muted)", width: 1.2, dash: "" }
	}

	## The last step of a failing path, by what its ends and its event are called.
	Fault : { from : Str, event : Str, to : Str, says : Str }

	no_fault : DrawStateGraph.Fault
	no_fault = { from: "", event: "", to: "", says: "" }

	## Events of one name between the same two states share an arrow:
	## `Arrive("ann")` and `Arrive("bo")` are "Arrive ×2".
	bundled : List(Decode.Row) -> List(Decode.Row)
	bundled = |rows| {
		tag = |r| {
			name = Decode.text(r, "event_name")
			(name.split_first("(").map_ok(|p| p.before)) ?? name
		}
		key = |r| "${Decode.text(r, "from_state_id")}>${Decode.text(r, "to_state_id")}>${tag(r)}"
		groups = rows.fold(
			{ order: [], held: Dict.empty() },
			|acc, r| {
				k = key(r)
				match acc.held.get(k) {
					Ok(list) => { ..acc, held: acc.held.insert(k, list.append(r)) }
					Err(_) => { order: acc.order.append(k), held: acc.held.insert(k, [r]) }
				}
			},
		)
		groups.order.map(
			|k| {
				list = groups.held.get(k) ?? []
				first = list.first() ?? []
				if list.len() < 2 {
					first
				} else {
					sum = list.fold(0.U64, |n, r| n + Decode.uint(r, "transition_count"))
					own = [
						("shown_name", "${tag(first)} ×${list.len().to_str()}"),
						("every_name", Str.join_with(list.map(|r| Decode.text(r, "event_name")), ", ")),
						("transition_count", sum.to_str()),
						("on_counterexample", if (list.any(|r| Decode.text(r, "on_counterexample") == "1")) "1" else "0"),
						("fault", if (list.any(|r| Decode.text(r, "fault") == "1")) "1" else ""),
					]
					own.concat(first)
				}
			},
		)
	}

	event_of : Decode.Row -> Str
	event_of = |e| {
		shown = Decode.text(e, "shown_name")
		if shown.is_empty() {
			Decode.text(e, "event_name")
		} else {
			shown
		}
	}

	graph : List(Decode.Row) -> Chart.Layout
	graph = |rows| DrawStateGraph.failing_graph(rows, DrawStateGraph.no_fault)

	## The graph with the step that breaks, if one of the arrows is that step.
	failing_graph : List(Decode.Row), DrawStateGraph.Fault -> Chart.Layout
	failing_graph = |recorded, fault| {
		is_fault = |e| !fault.event.is_empty() and Decode.text(e, "on_counterexample") == "1" and Decode.text(e, "from_label") == fault.from and Decode.text(e, "event_name") == fault.event and Decode.text(e, "to_label") == fault.to
		rows = DrawStateGraph.bundled(recorded.map(|e| if (is_fault(e)) [("fault", "1")].concat(e) else e))
		edges = rows.drop_if(|e| Decode.text(e, "from_state_id").is_empty() or Decode.text(e, "to_state_id").is_empty())
		broken = rows.find_first(|e| Decode.text(e, "fault") == "1").map_ok(|e| Decode.text(e, "to_state_id")) ?? ""
		nodes = DrawStateGraph.states(rows).map(|n| if (!broken.is_empty() and n.id == broken) { ..n, kind: Broken } else n)
		if nodes.is_empty() {
			return ChartFrame.none("No transitions between abstract states were recorded.")
		}
		if nodes.len() > DrawStateGraph.max_states or edges.len() > DrawStateGraph.max_edges {
			return ChartFrame.none("This graph has ${Fmt.plural(nodes.len(), "state", "states")} and ${Fmt.plural(edges.len(), "transition", "transitions")}, too many to draw. The table below lists every transition.")
		}
		plain = DrawStateGraph.naming(nodes.map(|n| n.title))
		# The box says it in words too.
		named = { ..plain, lines: plain.lines.map_with_index(|lines, i| if (nodes.get(i).map_ok(|n| n.kind) == Ok(Broken)) lines.append(fault.says) else lines) }
		index = Dict.from_list(nodes.map_with_index(|n, i| (n.id, i)))
		at = |e, key| index.get(Decode.text(e, key)) ?? 0
		label_box = |e| { width: ChartFrame.text_px(DrawStateGraph.event_of(e)) + 10, height: 18 }
		input = {
			..Layered.default_input,
			graph: {
				nodes: named.lines.map(ChartFrame.tag_size),
				edges: edges.map(
					|e| if DrawStateGraph.returns(nodes, at(e, "from_state_id"), at(e, "to_state_id")) {
						{ from: at(e, "to_state_id"), to: at(e, "from_state_id") }
					} else {
						{ from: at(e, "from_state_id"), to: at(e, "to_state_id") }
					},
				),
			},
			edge_labels: edges.map_with_index(|e, i| { edge: i, width: label_box(e).width, height: label_box(e).height, placement: Center }),
		}
		match Layered.layout(input, { ..Layered.default_settings, layer_gap: 20 }, Layered.default_run) {
			Err(problems) => ChartFrame.none("This graph could not be laid out: ${Str.join_with(problems.take_first(2).map(Layered.problem_to_str), " ")} The table below lists every transition.")
			Ok(result) => DrawStateGraph.drawn(nodes, edges, named, result)
		}
	}

	drawn : List(DrawStateGraph.State), List(Decode.Row), DrawStateGraph.Named, Layered.Result -> Chart.Layout
	drawn = |nodes, edges, named, result| {
		bounds = result.layout.bounds
		boxes = nodes.map_with_index(
			|n, i| {
				p = result.layout.positions.get(i) ?? { x: 0, y: 0 }
				lines = named.lines.get(i) ?? [n.title]
				size = ChartFrame.tag_size(lines)
				look = DrawStateGraph.style(n.kind)
				y = 0 - p.y
				{
					mark: Tag(p.x, y, { lines, fill: look.fill, line: look.line, width: look.width, dash: look.dash }),
					hit: { id: "", label: "${look.label}: ${n.title}", x: p.x, y, reach: Within({ x0: p.x - size.width / 2, x1: p.x + size.width / 2, y0: y + size.height / 2, y1: y - size.height / 2 }) },
				}
			},
		)
		index = Dict.from_list(nodes.map_with_index(|n, i| (n.id, i)))
		at = |e, key| index.get(Decode.text(e, key)) ?? 0
		joins = edges.map_with_index(
			|e, i| {
				event = DrawStateGraph.event_of(e)
				every = Decode.text(e, "every_name")
				failing = Decode.text(e, "on_counterexample") == "1"
				breaks = Decode.text(e, "fault") == "1"
				color = if breaks {
					"var(--bad)"
				} else if failing {
					"var(--c0)"
				} else {
					"var(--muted)"
				}
				anchor = result.label_anchors.get(i) ?? { x: 0, y: 0 }
				route = result.layout.routes.get(i).map_ok(DrawStateGraph.points) ?? []
				(half, y) = (ChartFrame.text_px(event) / 2 + 5, 0 - anchor.y)
				{
					way: Way({
						points: if DrawStateGraph.returns(nodes, at(e, "from_state_id"), at(e, "to_state_id")) {
							route.fold([], |out, point| [point].concat(out))
						} else {
							route
						},
						color,
						width: if breaks {
							4
						} else if failing {
							2.4
						} else {
							1.3
						},
					}),
					text: Caption(
						anchor.x,
						y,
						event,
						if breaks {
							"var(--bad)"
						} else {
							"var(--ink)"
						},
					),
					hit: {
						id: event,
						label: "${if (every.is_empty()) event else every}: ${Decode.text(e, "from_label")} → ${Decode.text(e, "to_label")}, ${Fmt.plural(Decode.uint(e, "transition_count"), "time", "times")}${
							if failing {
								", on the failing path"
							} else {
								""
							}
						}",
						x: anchor.x,
						y,
						reach: Within({ x0: anchor.x - half, x1: anchor.x + half, y0: y + 9, y1: y - 9 }),
					},
					failing,
					breaks,
				}
			},
		)
		# Counterexample arrows are drawn last so no other covers them.
		ordered = joins.keep_if(|j| !j.failing).concat(joins.keep_if(|j| j.failing and !j.breaks)).concat(joins.keep_if(|j| j.breaks))
		kinds = [Start, AtRest, Stranded].keep_if(|kind| nodes.any(|n| n.kind == kind)).map(DrawStateGraph.style).map(|look| { label: look.label, symbol: Fill, color: look.line })
		{
			..ChartFrame.blank,
			about: "${Fmt.plural(nodes.len(), "state", "states")} joined by ${Fmt.plural(edges.len(), "transition", "transitions")}. Rows run from the start states down.",
			height: (bounds.height + 8).ceiling_to_u64_try() ?? 0,
			room: Exactly(((bounds.width + 10).ceiling_to_u64_try() ?? 0)),
			x: ChartFrame.hidden([bounds.x - 4, bounds.x + bounds.width + 4]),
			y: ChartFrame.hidden([4 - bounds.y, 0 - bounds.y - bounds.height - 4]),
			marks: ordered.map(|j| j.way).concat(boxes.map(|b| b.mark)).concat(joins.map(|j| j.text)),
			hits: boxes.map(|b| b.hit).concat(joins.map(|j| j.hit)),
			keys: kinds.concat(
				[
					if joins.any(|j| j.failing and !j.breaks) {
						[{ label: "On the failing path", symbol: Line, color: "var(--c0)" }]
					} else {
						[]
					},
					if joins.any(|j| j.breaks) {
						[{ label: "The step that fails", symbol: Line, color: "var(--bad)" }]
					} else {
						[]
					},
				].join(),
			),
			names: named.key,
		}
	}
}

row : Str, Str, Str -> Decode.Row
row = |from, event, to| [("from_state_id", from), ("from_label", "S${from}"), ("from_depth", from), ("to_state_id", to), ("to_label", "S${to}"), ("to_depth", to), ("event_name", event), ("transition_count", "1")]

boxes_of : Chart.Layout -> List(Str)
boxes_of = |frame| frame.marks.fold(
	[],
	|out, m| match m {
		Tag(_, _, t) => out.append(Str.join_with(t.lines, "/"))
		_ => out
	},
)

ways_of : Chart.Layout -> List(List((F64, F64)))
ways_of = |frame| frame.marks.fold(
	[],
	|out, m| match m {
		Way(w) => out.append(w.points)
		_ => out
	},
)

## A cycle: both edges are drawn, the back edge too.
expect {
	frame = DrawStateGraph.graph([row("0", "Go", "1"), row("1", "Back", "0")])
	boxes_of(frame) == ["S0", "S1"] and ways_of(frame).len() == 2 and ways_of(frame).all(|w| w.len() >= 2)
}

## The start state is in the top row, and the arrow of an edge that returns
## to it ends there. Left to itself, the layout put another state on top.
expect {
	frame = DrawStateGraph.graph([row("0", "Arrive", "1"), row("1", "Arrive", "2"), row("1", "Enter", "3"), row("2", "Enter", "4"), row("3", "Arrive", "4"), row("3", "Leave", "0"), row("4", "Arrive", "5"), row("4", "Leave", "1"), row("5", "Leave", "2")])
	heights = frame.marks.fold(
		[],
		|out, m| match m {
			Tag(_, y, _) => out.append(y)
			_ => out
		},
	)
	start = heights.first() ?? 0
	back = ways_of(frame).get(5) ?? []
	(first, last) = (back.first() ?? (0, 0), back.last() ?? (0, 0))
	heights.len() == 6 and heights.drop_first(1).all(|y| y < start) and first.1 < last.1
}

## Two arrivals between the same states share an arrow. The step that breaks
## the rule has its own look, and so has the state it leads to.
expect {
	hot = |r| r.append(("on_counterexample", "1"))
	rows = [hot(row("0", "Arrive(1)", "1")), row("0", "Arrive(2)", "1"), hot(row("1", "Enter", "2"))]
	frame = DrawStateGraph.failing_graph(rows, { from: "S1", event: "Enter", to: "S2", says: "breaks the rule" })
	labels = frame.hits.keep_if(|h| !h.id.is_empty()).map(|h| h.id)
	colors = frame.marks.fold(
		[],
		|out, m| match m {
			Way(w) => out.append(w.color)
			_ => out
		},
	)
	labels == ["Arrive ×2", "Enter"] and colors == ["var(--c0)", "var(--bad)"] and boxes_of(frame) == ["S0", "S1", "S2/breaks the rule"]
		and boxes_of(DrawStateGraph.graph(rows)).last() == Ok("S2")
}

## A self-loop has length: it leaves its box and returns.
expect {
	loops = ways_of(DrawStateGraph.graph([row("0", "Wait", "0")]))
	loops.len() == 1 and loops.all(|w| w.len() >= 4)
}

## Two events between the same states take different ways, and each can be
## picked by its own label.
expect {
	frame = DrawStateGraph.graph([row("0", "Pay", "1"), row("0", "Cancel", "1")])
	labels = frame.hits.keep_if(|h| !h.id.is_empty())
	Set.from_list(ways_of(frame).map(|w| Str.join_with(w.map(|(x, y)| "${ChartFrame.px(x)},${ChartFrame.px(y)}"), " "))).len() == 2 and labels.map(|h| h.id) == ["Pay", "Cancel"] and labels.first().map_ok(|h| ChartFrame.px(h.x)) != labels.last().map_ok(|h| ChartFrame.px(h.x))
}

## A state joined to nothing else but itself, and one row naming only a
## state, are still drawn.
expect boxes_of(DrawStateGraph.graph([row("0", "Go", "1"), [("from_state_id", "7"), ("from_label", "Alone"), ("from_depth", "0")]])) == ["S0", "S1", "Alone"]

expect DrawStateGraph.graph([]).empty.starts_with("No transitions")

## Above the limit the chart says so and points to the table.
expect {
	many = (0.U64).until(DrawStateGraph.max_states + 1).map(|i| row(i.to_str(), "Go", (i + 1).to_str())).collect()
	frame = DrawStateGraph.graph(many)
	frame.marks.is_empty() and frame.empty.contains("table below")
}

## The boxes of states that are one record show what differs. These were
## both cut to `{ holder: 0,`.
expect DrawStateGraph.naming(["{ holder: 0, inside: 0, waiting: 1 }", "{ holder: 0, inside: 1, waiting: 0 }"]) == { lines: [["inside: 0", "waiting: 1"], ["inside: 1", "waiting: 0"]], key: [("Every state", "holder: 0")] }

## Commas inside a field do not split it.
expect DrawStateGraph.fields("{ names: [\"a, b\", \"c\"], at: (1, 2) }").map(|f| f.text) == ["names: [\"a, b\", \"c\"]", "at: (1, 2)"]

expect {
	long = ["OrderPlaced, waiting for the first payment", "OrderPlaced, waiting for the second payment"]
	DrawStateGraph.naming(long) == { lines: [["1"], ["2"]], key: [("1", "OrderPlaced, waiting for the first payment"), ("2", "OrderPlaced, waiting for the second payment")] }
}
