import Once
import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import ChartFrame
import Decode
import Flame
import Fmt
import Profile
import Scan

## Use the existing tree for absolute weights. Scaling changes use the
## signed difference between independently normalized stack shares.
DrawFlame := [].{
	frame : Decode.Row -> Profile.Frame
	frame = |r| {
		name: Decode.text(r, "name"),
		mod_name: Decode.text(r, "module"),
		line: Decode.uint(r, "line"),
		kind: Profile.kind_of(Decode.text(r, "kind")),
		inlined: Decode.text(r, "inlined") == "1",
	}

	frame_key : Decode.Row -> Str
	frame_key = |r| {
		f = DrawFlame.frame(r)
		Flame.fn_key({ name: f.name, mod_name: f.mod_name, kind: f.kind })
	}

	focus_key : Str -> Str
	focus_key = |id| {
		parts = id.split_on("@")
		if parts.len() > 1 and (U64.from_str(parts.first() ?? "")).is_ok() {
			Str.join_with(parts.drop_first(1), "@")
		} else {
			id
		}
	}

	## The frame a selection stands for: a frame id, a box of the flame graph,
	## or a function's own key.
	frame_of : List(Decode.Row), Str -> Decode.Row
	frame_of = |frames, focused| {
		key = DrawFlame.focus_key(focused)
		if key.is_empty() {
			[]
		} else {
			own = frames.keep_if(|r| Decode.text(r, "frame_id") == key or DrawFlame.frame_key(r) == key or Decode.text(r, "name") == key)
			own.find_first(|r| Decode.uint(r, "line") > 0) ?? (own.first() ?? [])
		}
	}

	## A picker's rows: each function once, keyed by the id of its first
	## frame with a line, after a row for no selection.
	choices : List(Decode.Row) -> List(Decode.Row)
	choices = |frames| {
		placed = frames.keep_if(|r| Decode.uint(r, "line") > 0).concat(frames.keep_if(|r| Decode.uint(r, "line") == 0))
		found = placed.fold(
			{ seen: Set.empty(), out: [] },
			|held, r| {
				key = DrawFlame.frame_key(r)
				if held.seen.contains(key) {
					held
				} else {
					module_ = Decode.text(r, "module")
					line = Decode.uint(r, "line")
					place = if line > 0 {
						"${module_}:${line.to_str()}"
					} else {
						module_
					}
					label = Str.join_with([Fmt.pretty_fn(Decode.text(r, "name")), place].drop_if(Str.is_empty), " · ")
					{ seen: held.seen.insert(key), out: held.out.append([("frame_id", Decode.text(r, "frame_id")), ("choice", label), ("key", key)]) }
				}
			},
		)
		[[("frame_id", ""), ("choice", "No function selected"), ("key", "")]].concat(found.out)
	}

	## The picker row for a selection made anywhere on the page.
	choice_id : List(Decode.Row), List(Decode.Row), Str -> Str
	choice_id = |frames, rows, focused| {
		picked = DrawFlame.frame_of(frames, focused)
		if picked.is_empty() {
			""
		} else {
			key = DrawFlame.frame_key(picked)
			rows.find_first(|r| Decode.text(r, "key") == key).map_ok(|r| Decode.text(r, "frame_id")) ?? ""
		}
	}

	Role : [Entry, Library, Other]

	Sample : { stack : U64, series : Str, weight : U64, other : U64 }

	## The recorded stacks once read: each a list of functions, root first.
	Indexed : { fns : List(Flame.Fn), roles : List(DrawFlame.Role), stacks : List(List(U64)), samples : List(DrawFlame.Sample) }

	indexed : Decode.Slice -> DrawFlame.Indexed
	indexed = |data| {
		frames = Decode.rows(data, "frames")
		stack_rows = Decode.rows(data, "stacks")
		{ fns, of_frame } = Flame.functions(frames.map(DrawFlame.frame))
		fn_ids = Dict.from_list(frames.map_with_index(|r, i| (Decode.uint(r, "frame_id"), of_frame.get(i) ?? 0)))
		stack_ids = Dict.from_list(stack_rows.map_with_index(|r, i| (Decode.uint(r, "stack_id"), i)))
		{
			fns,
			roles: fns.map(
				|f| match f.kind {
					Platform if ["roc_star_run", "run_for_host!", "Target.run!"].contains(f.name) => Entry
					Runtime => Library
					_ => Other
				},
			),
			stacks: stack_rows.map(|r| ((Scan.uints(Decode.text(r, "frame_ids_json").to_utf8(), 0).map_ok(|result| result.value)) ?? []).keep_oks(|id| fn_ids.get(id))),
			samples: Decode.rows(data, "weights").keep_oks(
				|r| stack_ids.get(Decode.uint(r, "stack_id")).map_ok(|stack| { stack, series: Decode.text(r, "series"), weight: Decode.uint(r, "weight"), other: Decode.uint(r, "diff_weight") }),
			),
		}
	}

	## The samples of one series. A comparison has no series.
	of_series : DrawFlame.Indexed, Str -> List(DrawFlame.Sample)
	of_series = |rows, series| rows.samples.keep_if(|s| s.series.is_empty() or s.series == series)

	tree : DrawFlame.Indexed, Str, (DrawFlame.Sample -> U64), Flame.Options -> Flame.Tree
	tree = |rows, series, weight_of, opts| Flame.tree_of(rows.fns, DrawFlame.of_series(rows, series).map(|s| { ids: rows.stacks.get(s.stack) ?? [], weight: weight_of(s) }), opts)

	Diff : { left : Flame.Tree, right : Flame.Tree, dropped : U64, even : Bool, first : Str, last : Str }
	Settings : { search : Str, fold : Bool, inverted : Bool, trim : Bool }

	common_length : List(U64), List(U64), U64 -> U64
	common_length = |a, b, most| {
		var $n = 0
		while $n < most and $n < a.len() and $n < b.len() and a.get($n) == b.get($n) {
			$n = $n + 1
		}
		$n
	}

	## How many frames at the outer end of a stack belong to roc-star: down to
	## the last of its entry points, and the runtime frames that lead from there
	## to other code. At least one frame stays.
	harness : List(DrawFlame.Role), List(U64) -> U64
	harness = |roles, stack| {
		role = |i| roles.get(stack.get(i) ?? 0) ?? Other
		var $end = 0.U64
		var $i = 0.U64
		while $i < stack.len() {
			if role($i) == Entry {
				$end = $i + 1
			}
			$i = $i + 1
		}
		if $end == 0 {
			return 0
		}
		var $after = $end
		while $after < stack.len() and role($after) == Library {
			$after = $after + 1
		}
		(if ($after < stack.len()) $after else $end).min(stack.len() - 1)
	}

	Trimmed : { rows : DrawFlame.Indexed, dropped : U64, even : Bool, first : Str, last : Str }

	## The stacks without the harness around them. Each stack loses its own
	## harness frames, as one that began in the host has none, and then what all
	## of them have in common but for one frame. No weight is lost.
	trimmed_indexed : DrawFlame.Indexed, Bool, Str -> DrawFlame.Trimmed
	trimmed_indexed = |rows, diff, series| {
		shown = |s| (diff or s.series.is_empty() or s.series == series) and (s.weight > 0 or (diff and s.other > 0))
		used = Set.from_list(rows.samples.keep_if(shown).map(|s| s.stack))
		bare = rows.stacks.map(
			|s| {
				own = DrawFlame.harness(rows.roles, s)
				{ own, rest: s.drop_first(own) }
			},
		)
		of_used = used.to_list().keep_oks(|i| bare.get(i))
		outer = of_used.first().map_ok(|b| b.rest) ?? []
		common = of_used.fold(outer.len(), |n, b| DrawFlame.common_length(outer, b.rest, n)).max(1) - 1
		cut = |b| if DrawFlame.common_length(outer, b.rest, common) == common {
			b.own + common
		} else {
			b.own
		}
		most = of_used.fold(0.U64, |n, b| n.max(cut(b)))
		if most == 0 {
			return { rows, dropped: 0, even: True, first: "", last: "" }
		}
		longest = used.to_list().find_first(|i| bare.get(i).map_ok(|b| cut(b) == most) ?? False) ?? 0
		name = |i| Fmt.pretty_fn((rows.fns.get((rows.stacks.get(longest) ?? []).get(i) ?? 0) ?? { name: "?", mod_name: "", kind: Unknown }).name)
		{
			rows: { ..rows, stacks: bare.map(|b| b.rest.drop_first(cut(b) - b.own)) },
			dropped: most,
			even: of_used.all(|b| cut(b) == most),
			first: name(0),
			last: name(most - 1),
		}
	}

	## What the trimming did, or why it can do nothing.
	trim_words : { dropped : U64, even : Bool, first : Str, last : Str }, { inverted : Bool, on : Bool } -> Str
	trim_words = |t, now| if now.inverted {
		"Trim outer harness is available in normal view."
	} else if t.dropped == 0 {
		"There is no outer harness to trim in these stacks."
	} else if !now.on {
		""
	} else {
		most = if t.even {
			""
		} else {
			"up to "
		}
		"Collapsed ${most}${Fmt.plural(t.dropped, "outer frame", "outer frames")} (${t.first} … ${t.last})."
	}

	shares : Decode.Slice, Flame.Options -> DrawFlame.Diff
	shares = |data, opts| {
		rows = DrawFlame.indexed(data)
		{
			left: DrawFlame.tree(rows, "", |s| s.weight, opts),
			right: DrawFlame.tree(rows, "", |s| s.other, opts),
			dropped: 0,
			even: True,
			first: "",
			last: "",
		}
	}

	diff_view : Signal(ctx, Decode.Slice), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	diff_view = |data, selection| DrawFlame.workbench(data, Engine.const(""), selection, True)

	bench_graph : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	bench_graph = |data, series, selection| DrawFlame.workbench(data, series, selection, False)

	workbench : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str), Bool -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	workbench = |data, series, selection, diff| {
		initial : DrawFlame.Settings
		initial = { search: "", fold: False, inverted: False, trim: True }
		# A signal is worked out again for each reader. What is made from every
		# stack is held, so it is made once a change.
		Once.derive(
			data.map(DrawFlame.indexed),
			|held| Engine.state(
				initial,
				|cfg| {
					opts = cfg.signal().map(|s| { fold: s.fold, inverted: s.inverted })
					trim_on = cfg.signal().map(|s| s.trim)
					Once.derive(
						{ rows: held.lift().read(), series: series.lift().lift(), opts, trim_on }.Engine.Signal.map(|d| DrawFlame.built(d.rows, d.series, d.opts, d.trim_on, diff)),
						|trees| DrawFlame.bench_page(trees, held.lift().lift(), data.lift().lift().lift(), series.lift().lift().lift(), cfg.lift(), selection, diff),
					)
				},
			),
		)
	}

	built : DrawFlame.Indexed, Str, Flame.Options, Bool, Bool -> DrawFlame.Diff
	built = |raw, series, opts, trim_on, diff| {
		# What it could trim is known when it is off too.
		able = DrawFlame.trimmed_indexed(raw, diff, series)
		rows = if (trim_on and !opts.inverted) able.rows else raw
		right = DrawFlame.tree(rows, series, if (diff) |s| s.other else |s| s.weight, opts)
		left = if (diff) DrawFlame.tree(rows, series, |s| s.weight, opts) else right
		{ left, right, dropped: able.dropped, even: able.even, first: able.first, last: able.last }
	}

	bench_page : Once(ctx, DrawFlame.Diff), Once(ctx, DrawFlame.Indexed), Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.State(ctx, DrawFlame.Settings), Engine.Cell(st, Str), Bool -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	bench_page = |tree_once, held, data, series, cfg, selection, diff| {
		trees = tree_once.read()
		opts = cfg.signal().map(|s| { fold: s.fold, inverted: s.inverted })
		query = cfg.signal().map(|s| s.search)
		zoom = trees.map2(
			selection.signal(),
			|d, id| {
				node = U64.from_str(id.split_on("@").first() ?? "") ?? 0
				if id.contains("@") and node < d.right.node_fn.len() and Flame.fn_key(Flame.fn_of(d.right, node)) == DrawFlame.focus_key(id) {
					node
				} else {
					0
				}
			},
		)
		focused = data.map2(
			selection.signal(),
			|doc, id| {
				key = DrawFlame.focus_key(id)
				frames = Decode.rows(doc, "frames")
				frames.find_first(|r| Decode.text(r, "frame_id") == key).map_ok(DrawFlame.frame_key) ?? key
			},
		)
		geometry = { trees, query, zoom, focused, opts }.Engine.Signal.map(|d| DrawFlame.layout(d.trees, d.zoom, d.query, d.focused, { diff, inverted: d.opts.inverted }))
		breadcrumb = trees.map2(
			zoom,
			|d, node| Flame.path(d.right, node).map(
				|i| {
					f = Flame.fn_of(d.right, i)
					{ id: node_key(i, f), label: Fmt.pretty_fn(f.name) }
				},
			),
		)
		label = if diff {
			"Stack shares compared"
		} else {
			"Stack shares"
		}
		Html.div(
			"suite-lenses",
			[
				Html.div(
					"toolbar",
					[
						Html.text_input(Engine.const("Search stacks"), Search, query, [Engine.class("chart-search"), Engine.attr("placeholder", "Search functions")], cfg.set_value(|s, value| { ..s, search: value })),
						DrawFlame.toggle("Collapse library frames", "chip", opts.map(|o| o.fold), Engine.const(False), cfg.update(|s| { ..s, fold: !s.fold })),
						DrawFlame.toggle("Inverted", "chip", opts.map(|o| o.inverted), Engine.const(False), cfg.update(|s| { ..s, inverted: !s.inverted })),
						# Upside down there is no outer end to trim, and some stacks have no
						# harness. The choice is kept, and it does not look active while it
						# does nothing.
						DrawFlame.toggle("Trim outer harness", "chip", trees.map2(cfg.signal(), |d, s| s.trim and !s.inverted and d.dropped > 0), trees.map2(opts, |d, o| o.inverted or d.dropped == 0), cfg.update(|s| { ..s, trim: !s.trim })),
						# It has its place before there is a zoom to leave.
						Html.action_button(Engine.const("Back to the whole stack"), zoom.map(|z| z == 0), [Engine.class("chip")], Engine.handle(|_| [selection.set("")])),
					],
				),
				# One short line with a place of its own. All other words stand below
				# the graph: none of these controls may move what the reader points at.
				Html.p_s(
					trees.map2(
						query,
						|d, text| if text.is_empty() {
							""
						} else {
							"Matched ${Fmt.share(DrawFlame.matched(d.right, text))} of selected weight"
						},
					),
					[Engine.class("muted suite-flame-matched")],
				),
				Html.div(
					"flame-room",
					[
						Chart.view(
							if diff {
								"suite-flame-diff"
							} else {
								"bench-flame"
							},
							label,
							geometry,
							|id| [selection.set(id)],
						),
					],
				),
				Engine.when(
					opts.map(|o| o.fold or !diff),
					|| Html.div(
						"",
						[
							if diff {
								Engine.text("")
							} else {
								Html.p_s({ trees, zoom, series, opts }.Engine.Signal.map(|d| DrawFlame.readout(d.trees.right, d.zoom, d.series, d.opts.inverted)), [Engine.class("suite-flame-readout"), Engine.test_id("flame-readout")])
							},
							Engine.when(
								opts.map(|o| o.fold),
								|| Html.p_s(
									{ held: held.read(), series }.Engine.Signal.map(
										|d| if diff {
											DrawFlame.kept_weight
										} else {
											whole = DrawFlame.tree(d.held, d.series, |s| s.weight, { fold: False, inverted: False })
											"${DrawFlame.kept_weight} ${DrawFlame.attribution(whole, d.series)}"
										},
									),
									[Engine.class("muted"), Engine.test_id("flame-attribution")],
								),
								|| Engine.text(""),
							),
						],
					),
					|| Engine.text(""),
				),
				Engine.when(
					zoom.map(|z| z > 0),
					|| Html.div(
						"toolbar suite-flame-crumbs",
						[
							Engine.each(
								breadcrumb.map(|xs| Engine.Rows.distinct(xs, |row| row.id)),
								|row| {
									Html.action_button(row.field(|r| r.label), Engine.const(False), [Engine.class("suite-crumb-chip")], Engine.handle_by(row.field(|r| r.id), |id, _| [selection.set(id)]))
								},
							),
						],
					),
					|| Engine.text(""),
				),
				Html.p_s(
					trees.map2(cfg.signal(), |d, s| DrawFlame.trim_words({ dropped: d.dropped, even: d.even, first: d.first, last: d.last }, { inverted: s.inverted, on: s.trim })),
					[Engine.class("muted"), Engine.test_id("flame-trimmed")],
				),
				Html.p_s(
					trees.map2(
						zoom,
						|d, z| {
							shown = if diff {
								"Width is the selected case's share; colour is the change from the compared case. Select a box to zoom in."
							} else {
								"Select a box to zoom in."
							}
							Str.join_with([shown, DrawFlame.too_narrow(d.right, z)].drop_if(Str.is_empty), " ")
						},
					),
					[Engine.class("muted"), Engine.test_id("flame-narrow")],
				),
				Engine.when(Engine.const(!diff), || DrawFlame.ranking(tree_once, focused, selection), || Engine.text("")),
			],
		)
	}

	## A switch that shows and tells its state from one value.
	toggle : Str, Str, Signal(ctx, Bool), Signal(ctx, Bool), Engine.HandlerOf(ctx, Engine.Click) -> Elem(ctx)
	toggle = |label, class, on, disabled, change| Html.action_button(
		Engine.const(label),
		disabled,
		[
			Engine.class_s(on.map(|yes| Str.join_with([class, if (yes) "active" else ""].drop_if(Str.is_empty), " "))),
			Engine.attr_s("aria-pressed", on.map(|yes| if (yes) "true" else "false")),
		],
		change,
	)

	kept_weight : Str
	kept_weight = "Unknown frames and stacks without app code remain in the total."

	## How much of the whole is known to pass through the app's own functions.
	## The rest is said too, and what of it may be app code.
	attribution : Flame.Tree, Str -> Str
	attribution = |whole, series| {
		is_named = |f| f.kind == Roc and !Flame.is_address(f.name)
		total = whole.grand_total
		named_ = Flame.weight(whole, is_named)
		rest = total - named_.min(total)
		unclear = Flame.weight(whole, |f| is_named(f) or f.kind == Unknown or Flame.is_address(f.name)).max(named_) - named_
		said = |n| DrawFlame.amount(n, series)
		maybe = if unclear == 0 {
			""
		} else {
			" For ${said(unclear)} the recording has code of unknown origin."
		}
		if total == 0 {
			""
		} else if named_ == 0 {
			noun = if series.starts_with("cpu") {
				"samples"
			} else if series.contains("bytes") {
				"requested bytes"
			} else {
				"allocation calls"
			}
			be = if total == 1 and !series.contains("bytes") {
				"was"
			} else {
				"were"
			}
			"No ${noun} were attributed to named app functions. ${said(total)} ${be} recorded elsewhere.${maybe}"
		} else if rest == 0 {
			"All of it, ${said(total)}, passed through named app functions."
		} else {
			"${if (series.contains("bytes")) said(named_) else Fmt.grouped(named_)} of ${said(total)} (${Fmt.share(named_.to_f64() / total.to_f64())}) passed through named app functions, and ${said(rest)} did not.${maybe}"
		}
	}

	amount : U64, Str -> Str
	amount = |n, series| if series.starts_with("cpu") {
		Fmt.plural(n, "sample", "samples")
	} else if series.contains("bytes") {
		Fmt.unit(n.to_f64(), "bytes")
	} else {
		Fmt.plural(n, "allocation call", "allocation calls")
	}

	## Which way the graph is to be read, for the eye and for a screen reader.
	direction : Bool -> Str
	direction = |inverted| if (inverted) "Callees are above callers." else "Callers are above callees."

	## The whole name of the selected call, who called it, and what its share
	## is a share of. Boxes on a phone are too narrow for a name.
	readout : Flame.Tree, U64, Str, Bool -> Str
	readout = |tree_, node, series, inverted| {
		all = DrawFlame.amount(tree_.grand_total, series)
		if tree_.grand_total == 0 {
			""
		} else if node == 0 or node >= tree_.node_fn.len() {
			"Whole width: ${all}. ${DrawFlame.direction(inverted)}"
		} else {
			f = Flame.fn_of(tree_, node)
			up = tree_.parent.get(node) ?? 0
			caller = if up == 0 {
				""
			} else {
				", under ${Fmt.pretty_fn(Flame.fn_of(tree_, up).name)}"
			}
			n = tree_.total.get(node) ?? 0
			"${DrawFlame.named(f)}${caller}: ${DrawFlame.amount(n, series)}, ${Fmt.share(n.to_f64() / tree_.grand_total.to_f64())} of ${all}."
		}
	}

	named : Flame.Fn -> Str
	named = |f| Str.join_with([Fmt.pretty_fn(f.name), f.mod_name].drop_if(Str.is_empty), " in ")

	Ranked : { id : Str, key : Str, label : Str, share : F64, address : Bool }

	## Every function with the weight of the stacks it is in, each stack once.
	## `id` is its largest box.
	ranked : Flame.Tree -> List(DrawFlame.Ranked)
	ranked = |tree_| {
		if tree_.grand_total == 0 {
			return []
		}
		var $sums = Dict.empty()
		var $node = 1.U64
		while $node < tree_.node_fn.len() {
			own = tree_.node_fn.get($node) ?? 0
			var $up = tree_.parent.get($node) ?? 0
			while $up > 0 and (tree_.node_fn.get($up) ?? 0) != own {
				$up = tree_.parent.get($up) ?? 0
			}
			if $up == 0 {
				n = tree_.total.get($node) ?? 0
				held = $sums.get(own) ?? { sum: 0.U64, best: 0.U64, node: $node }
				$sums = $sums.insert(
					own,
					{
						sum: held.sum + n,
						best: held.best.max(n),
						node: if n > held.best {
							$node
						} else {
							held.node
						},
					},
				)
			}
			$node = $node + 1
		}
		$sums.to_list().map(
			|(_, r)| {
				f = Flame.fn_of(tree_, r.node)
				{ id: node_key(r.node, f), key: Flame.fn_key(f), label: DrawFlame.named(f), share: r.sum.to_f64() / tree_.grand_total.to_f64(), address: Flame.is_address(f.name) }
			},
		).sort_with(
			|a, b| if a.share > b.share {
				Before
			} else if a.share < b.share {
				After
			} else {
				Same
			},
		)
	}

	## The same calls as a list, for a reader who cannot read or hit the boxes.
	## Code without a name is one group, which opens to each exact address.
	ranking : Once(ctx, DrawFlame.Diff), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	ranking = |trees, focused, selection| {
		Once.derive(trees.read().map(|d| DrawFlame.ranked(d.right)), |rows| DrawFlame.ranking_of(trees.lift().read(), rows, focused.lift(), selection))
	}

	ranking_of : Signal(ctx, DrawFlame.Diff), Once(ctx, List(DrawFlame.Ranked)), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	ranking_of = |trees, ranks, focused, selection| {
		rows = ranks.read()
		with_name = rows.map(|rs| rs.drop_if(|r| r.address))
		addresses = rows.map(|rs| rs.keep_if(|r| r.address))
		Engine.when(
			rows.map(|rs| !rs.is_empty()),
			# A profile has hundreds of functions, more rows than the rest of the
			# page, so each list is made when it is first opened.
			|| Engine.state(
				False,
				|opened| Engine.element(
					"details",
					[Engine.class("suite-flame-ranking"), Engine.test_id("flame-ranking")],
					[
						Engine.element("summary", [Engine.test_id("flame-ranking-count"), Engine.on_click(opened.set_value(|_, _| True))], [Engine.text_s(with_name.lift().map(|rs| "Functions by share (${rs.len().to_str()})"))]),
						Engine.when(opened.signal(), || ranking_list(with_name.lift(), focused.lift(), selection), || Engine.text("")),
						Engine.when(
							addresses.lift().map(|rs| !rs.is_empty()),
							|| Engine.state(
								False,
								|unnamed| Engine.element(
									"details",
									[Engine.test_id("flame-addresses")],
									[
										Engine.element("summary", [Engine.test_id("flame-addresses-total"), Engine.on_click(unnamed.set_value(|_, _| True))], [Engine.text_s(trees.lift().lift().map2(addresses.lift().lift(), |d, rs| DrawFlame.nameless(d.right, rs.len())))]),
										Engine.when(unnamed.signal(), || ranking_list(addresses.lift().lift(), focused.lift().lift(), selection), || Engine.text("")),
									],
								),
							),
							|| Engine.text(""),
						),
					],
				),
			),
			|| Engine.text(""),
		)
	}

	nameless : Flame.Tree, U64 -> Str
	nameless = |tree_, count| {
		n = Flame.weight(tree_, |f| Flame.is_address(f.name))
		"${Fmt.plural(count, "address", "addresses")} without a name, in ${Fmt.share(n.to_f64() / tree_.grand_total.max(1).to_f64())} of the total"
	}

	matched : Flame.Tree, Str -> F64
	matched = |tree_, query| if query.is_empty() or tree_.grand_total == 0 {
		0
	} else {
		Flame.weight(tree_, |f| matches(f, query)).to_f64() / tree_.grand_total.to_f64()
	}

	## The colour of a frame by who owns the code.
	kind_key : Profile.Kind -> { label : Str, color : Str }
	kind_key = |kind| match kind {
		Roc => { label: "Your Roc code", color: "var(--c0)" }
		Platform => { label: "Platform", color: "var(--c2)" }
		Builtin => { label: "Builtins", color: "var(--c1)" }
		Runtime | Host => { label: "Runtime and host", color: "var(--warnc)" }
		Instrumentation => { label: "Instrumentation", color: "var(--bad)" }
		Unknown => { label: "Unknown", color: "var(--muted)" }
	}

	## Boxes are tints of the panel, so one ink reads on all of them in both
	## themes. At most two fifths of colour keep the text at 4.5:1 or better
	## on both surfaces.
	tint : Str, F64 -> Str
	tint = |color, percent| "color-mix(in srgb, ${color} ${Fmt.fixed(percent.min(40), 0)}%, var(--surface, var(--panel)))"

	## The narrowest box that is drawn, as a part of the width. It is 4 pixels
	## in the usual column. A narrower one cannot be read or hit, and turned
	## upside down a profile has thousands of them.
	least_width : F64
	least_width = 0.006

	## How many calls are not drawn, and that none of the weight is lost.
	too_narrow : Flame.Tree, U64 -> Str
	too_narrow = |tree_, zoom| {
		all = Flame.below(tree_, zoom) + Flame.path(tree_, zoom).drop_last(1).len()
		drawn = Flame.layout(tree_, zoom, DrawFlame.least_width).len()
		if tree_.grand_total == 0 or all <= drawn {
			""
		} else {
			"${Fmt.plural(all - drawn, "call is", "calls are")} too narrow to draw, each below ${Fmt.share(DrawFlame.least_width)} of the width. The box each came from keeps its weight."
		}
	}

	layout : DrawFlame.Diff, U64, Str, Str, { diff : Bool, inverted : Bool } -> Chart.Layout
	layout = |{ left, right, .. }, zoom, query, selected, { diff, inverted }| {
		if right.grand_total == 0 or (diff and left.grand_total == 0) {
			return ChartFrame.none(
				if diff {
					"A comparison needs recorded stack weights for both cases."
				} else {
					"No stack weights for this view."
				},
			)
		}
		rects = Flame.layout(right, zoom, DrawFlame.least_width)
		# A group below the least width itself stays blank: it is no gap to see.
		groups = Flame.joined(right, rects, zoom, DrawFlame.least_width).keep_if(|g| g.w >= DrawFlame.least_width).map(
			|g| {
				share = Fmt.share(g.weight.to_f64() / right.grand_total.to_f64())
				# The box has the short words, with the share first: it is often cut.
				words = "${Fmt.plural(g.calls, "call", "calls")} too narrow to draw"
				place = { x0: g.x, x1: g.x + g.w, y0: 0 - g.depth.to_f64(), y1: 0 - g.depth.to_f64() - 1 }
				{
					depth: g.depth,
					cell: Cell(place, { text: "${Fmt.fixed(100 * g.weight.to_f64() / right.grand_total.to_f64(), 0)}% in ${Fmt.plural(g.calls, "narrow call", "narrow calls")}", fill: DrawFlame.tint("var(--muted)", 10), ink: "var(--muted)", strong: False }),
					# Without an id it is read and not chosen: it is no one function.
					hit: { id: "", label: "${words} · ${share}", x: g.x + g.w / 2, y: 0 - g.depth.to_f64() - 0.5, reach: Within(place) },
				}
			},
		)
		count = groups.fold(rects.fold(1.U64, |h, r| h.max(r.depth + 1)), |h, g| h.max(g.depth + 1))
		# Trees use the same stack order, including zero weights, so node
		# indices denote the same path on both sides. Layout uses case B.
		details = rects.map(
			|r| {
				f = Flame.fn_of(right, r.node)
				a = (left.total.get(r.node) ?? 0).to_f64() / left.grand_total.to_f64()
				b = (right.total.get(r.node) ?? 0).to_f64() / right.grand_total.to_f64()
				delta = (b - a) * 100
				sign = if delta > 0.005 {
					"+"
				} else if delta < -0.005 {
					"−"
				} else {
					""
				}
				change = "${sign}${Fmt.fixed(delta.abs(), 2)} pp"
				shown = query.is_empty() or matches(f, query)
				fill = if !shown {
					DrawFlame.tint("var(--muted)", 10)
				} else if diff {
					DrawFlame.tint(
						if delta > 0.005 {
							"var(--bad)"
						} else if delta < -0.005 {
							"var(--c0)"
						} else {
							"var(--muted)"
						},
						if sign.is_empty() {
							15
						} else {
							18 + delta.abs() * 1.6
						},
					)
				} else {
					DrawFlame.tint(DrawFlame.kind_key(f.kind).color, 40)
				}
				name = Fmt.pretty_fn(f.name)
				place = { x0: r.x, x1: r.x + r.w, y0: 0 - r.depth.to_f64(), y1: 0 - r.depth.to_f64() - 1 }
				share = if diff {
					"${Fmt.share(a)} → ${Fmt.share(b)} (${change})"
				} else {
					Fmt.share(b)
				}
				{
					cell: Cell(
						place,
						{
							text: if diff and !sign.is_empty() {
								"${sign} ${name}"
							} else {
								name
							},
							fill,
							ink: if shown {
								"var(--ink)"
							} else {
								"var(--muted)"
							},
							strong: !selected.is_empty() and selected == Flame.fn_key(f),
						},
					),
					hit: {
						id: node_key(r.node, f),
						label: "${name} · ${Str.join_with([f.mod_name, share].drop_if(Str.is_empty), " · ")}",
						x: r.x + r.w / 2,
						y: 0 - r.depth.to_f64() - 0.5,
						reach: Within(place),
					},
				}
			},
		)
		kinds = rects.fold(
			[],
			|seen, r| {
				key = DrawFlame.kind_key(Flame.fn_of(right, r.node).kind)
				if seen.any(|k| k.label == key.label) {
					seen
				} else {
					seen.append(key)
				}
			},
		)
		{
			..ChartFrame.blank,
			about: "${Fmt.plural(rects.len(), "function call", "function calls")} in ${Fmt.plural(count, "level", "levels")}. ${DrawFlame.direction(inverted)} Width is the share of the recorded weight.",
			height: 22 * count,
			x: ChartFrame.hidden([0, 1]),
			y: ChartFrame.hidden([0, 0 - count.to_f64()]),
			marks: details.map(|d| d.cell).concat(groups.map(|g| g.cell)),
			hits: details.map(|d| d.hit).concat(groups.map(|g| g.hit)),
			keys: if diff {
				[
					{ label: "Larger share than before (+)", symbol: Fill, color: DrawFlame.tint("var(--bad)", 45) },
					{ label: "Smaller share (−)", symbol: Fill, color: DrawFlame.tint("var(--c0)", 45) },
					{ label: "Unchanged", symbol: Fill, color: DrawFlame.tint("var(--muted)", 15) },
				]
			} else {
				kinds.map(|k| { label: k.label, symbol: Fill, color: DrawFlame.tint(k.color, 40) })
			},
		}
	}
}

ranking_list : Signal(ctx, List(DrawFlame.Ranked)), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
	where [ctx.store : () -> Engine.Reach(ctx, st)]
ranking_list = |rows, focused, selection| Html.div(
	"bench-case-list",
	[
		Engine.each(
			rows.map(|rs| Engine.Rows.distinct(rs, |r| r.key)),
			|row| Engine.element(
				"button",
				[
					Engine.attr("type", "button"),
					Engine.attr_s("aria-pressed", row.field(|r| r.key).map2(focused.lift_row(), |key, now| if (key == now) "true" else "false")),
					Engine.on_click(Engine.handle_by(row.field(|r| r.id), |id, _| [selection.set(id)])),
				],
				[Html.span_s(row.field(|r| r.label), []), Html.span_s(row.field(|r| Fmt.share(r.share)), [Engine.class("mono")])],
			),
		),
	],
)

ascii_lower : Str -> Str
ascii_lower = |s| Str.from_utf8_lossy(
	s.to_utf8().map(
		|b| if b >= 65 and b <= 90 {
			b + 32
		} else {
			b
		},
	),
)

matches : Flame.Fn, Str -> Bool
matches = |f, query| {
	q = ascii_lower(query)
	ascii_lower(f.name).contains(q) or ascii_lower(f.mod_name).contains(q)
}

node_key : U64, Flame.Fn -> Str
node_key = |id, f| "${id.to_str()}@${Flame.fn_key(f)}"

expect DrawFlame.tint("red", 90).contains("red 40%,") and DrawFlame.tint("red", 18).contains("red 18%,")

expect {
	fixture = [
		(
			"frames",
			[
				[("frame_id", "10"), ("name", "scan"), ("kind", "roc")],
				[("frame_id", "20"), ("name", "decode"), ("kind", "roc")],
			],
		),
		(
			"stacks",
			[
				[("stack_id", "1"), ("frame_ids_json", "[10]")],
				[("stack_id", "2"), ("frame_ids_json", "[20]")],
			],
		),
		(
			"weights",
			[
				[("stack_id", "1"), ("weight", "10"), ("diff_weight", "900")],
				[("stack_id", "2"), ("weight", "90"), ("diff_weight", "100")],
			],
		),
	]
	diff = DrawFlame.shares(fixture, { fold: False, inverted: False })
	l = DrawFlame.layout(diff, 0, "", "", { diff: True, inverted: False })
	scan = l.hits.find_first(|h| h.label.starts_with("scan ·"))
	scan.map_ok(|h| h.reach) == Ok(Within({ x0: 0, x1: 0.9, y0: -1, y1: -2 })) and scan.map_ok(|h| h.label.contains("+80")) == Ok(True) and DrawFlame.matched(diff.right, "scan") == 0.9
}

## A function that calls itself counts once a stack, and the readout gives the
## whole name with what the share divides by.
expect {
	frame = |id, name| [("frame_id", id), ("name", name), ("module", "Main"), ("kind", "roc")]
	data = [
		("frames", [frame("1", "main"), frame("2", "walk"), frame("3", "Main:9#ab")]),
		("stacks", [[("stack_id", "1"), ("frame_ids_json", "[1,2,2]")], [("stack_id", "2"), ("frame_ids_json", "[1,3]")]]),
		("weights", [[("series", "cpu"), ("stack_id", "1"), ("weight", "30")], [("series", "cpu"), ("stack_id", "2"), ("weight", "10")]]),
	]
	tree_ = DrawFlame.tree(DrawFlame.indexed(data), "cpu", |s| s.weight, { fold: False, inverted: False })
	rows = DrawFlame.ranked(tree_)
	node = U64.from_str((rows.get(1).map_ok(|r| r.id) ?? "").split_on("@").first() ?? "") ?? 0
	rows.map(|r| (r.label, r.share)) == [("main in Main", 1), ("walk in Main", 0.75), ("lambda at Main:9 in Main", 0.25)]
		and DrawFlame.readout(tree_, node, "cpu", False) == "walk in Main, under main: 30 samples, ${Fmt.share(0.75)} of 40 samples."
		and DrawFlame.readout(tree_, 0, "allocs", True) == "Whole width: 40 allocation calls. Callees are above callers."
}

## Two functions with one name stay apart, and a box of the flame graph picks
## the same row as the frame it stands for.
expect {
	frames = [
		[("frame_id", "1"), ("name", "step"), ("module", "A"), ("line", "0"), ("kind", "roc")],
		[("frame_id", "2"), ("name", "step"), ("module", "B"), ("line", "4"), ("kind", "roc")],
		[("frame_id", "3"), ("name", "step"), ("module", "A"), ("line", "9"), ("kind", "roc")],
	]
	rows = DrawFlame.choices(frames)
	box = node_key(12, { name: "step", mod_name: "A", kind: Roc })
	rows.map(|r| Decode.text(r, "choice")) == ["No function selected", "step · B:4", "step · A:9"] and DrawFlame.choice_id(frames, rows, box) == "3" and DrawFlame.choice_id(frames, rows, "2") == "2" and DrawFlame.choice_id(frames, rows, "").is_empty()
}

## What a collapsed graph may say about the app: a stack with names, one
## without, and one of the host alone.
expect {
	page = |weights| [
		("frames", [[("frame_id", "1"), ("name", "run"), ("module", "main"), ("kind", "platform")], [("frame_id", "2"), ("name", "scan"), ("module", "Main"), ("kind", "roc")], [("frame_id", "3"), ("name", "0x7ff01"), ("kind", "unknown")], [("frame_id", "4"), ("name", "0x7ff02"), ("kind", "unknown")], [("frame_id", "5"), ("name", "[host] outside the Roc call"), ("kind", "host")]]),
		("stacks", [[("stack_id", "1"), ("frame_ids_json", "[1,2]")], [("stack_id", "2"), ("frame_ids_json", "[1,3,4]")], [("stack_id", "3"), ("frame_ids_json", "[5]")]]),
		("weights", weights.map(|(stack, n)| [("stack_id", stack), ("weight", n)])),
	]
	built = |weights, fold| DrawFlame.tree(DrawFlame.indexed(page(weights)), "", |s| s.weight, { fold, inverted: False })
	said = |weights, series| DrawFlame.attribution(built(weights, False), series)
	folded = built([("1", "6"), ("2", "3"), ("3", "1")], True)
	said([("1", "6")], "cpu") == "All of it, 6 samples, passed through named app functions."
		and said([("3", "2")], "allocs") == "No allocation calls were attributed to named app functions. 2 allocation calls were recorded elsewhere."
		and said([("1", "6"), ("2", "3"), ("3", "1")], "cpu") == "6 of 10 samples (60.0%) passed through named app functions, and 4 samples did not. For 3 samples the recording has code of unknown origin."
		# Collapsing keeps the whole weight, and the two addresses of one stack count once.
		and folded.grand_total == 10 and DrawFlame.nameless(folded, 2) == "2 addresses without a name, in 30.0% of the total"
		and DrawFlame.ranked(folded).keep_if(|r| r.address).len() == 2 and DrawFlame.ranked(folded).len() == 4
}

## One stack of the host beside the Roc stacks keeps no harness in the graph:
## each stack loses its own, a frame of the app with such a name stays, and the
## whole weight stays. Stacks without a harness leave nothing to trim.
expect {
	frame = |id, name, kind| [("frame_id", id), ("name", name), ("kind", kind)]
	data = |weights| [
		("frames", [frame("1", "roc_star_run", "platform"), frame("2", "run_for_host!", "platform"), frame("3", "Target.run!", "platform"), frame("4", "drivePending", "runtime"), frame("5", "tidy", "roc"), frame("6", "selected", "runtime"), frame("7", "[host] outside the Roc call", "host"), frame("8", "Target.run!", "roc")]),
		("stacks", [("1", "[1,2,3,4,5,8]"), ("2", "[1,2,6,4]"), ("3", "[7]"), ("4", "[1]"), ("5", "[5]")].map(|(id, ids)| [("stack_id", id), ("frame_ids_json", ids)])),
		("weights", weights.map(|(series, id, n)| [("series", series), ("stack_id", id), ("weight", n)])),
	]
	of = |weights, series| {
		trimmed = DrawFlame.trimmed_indexed(DrawFlame.indexed(data(weights)), False, series)
		tree_ = DrawFlame.tree(trimmed.rows, series, |s| s.weight, { fold: False, inverted: False })
		{ trimmed, total: tree_.grand_total, stacks: trimmed.rows.stacks }
	}
	said = |t, on, inverted| DrawFlame.trim_words({ dropped: t.dropped, even: t.even, first: t.first, last: t.last }, { on, inverted })
	mixed = of([("cpu", "1", "60"), ("cpu", "2", "30"), ("cpu", "3", "9"), ("cpu", "4", "1"), ("allocs", "3", "2")], "cpu")
	host = of([("cpu", "1", "60"), ("allocs", "3", "2")], "allocs")
	mixed.stacks == [[4, 7], [5, 3], [6], [0], [4]]
		and mixed.total == 100
		and said(mixed.trimmed, True, False) == "Collapsed up to 4 outer frames (roc_star_run … drivePending)."
		and said(mixed.trimmed, False, False).is_empty()
		and host.total == 2
		and said(host.trimmed, True, False) == "There is no outer harness to trim in these stacks."
}

## Upside down one stack in three ends in a function of its own. Those share one
## block as wide as their weight, and with the drawn boxes they fill the width.
expect {
	ids : List(U64)
	ids = (1.U64).to(200).collect()
	data = [
		("frames", ids.map(|i| [("frame_id", i.to_str()), ("name", "f${i.to_str()}"), ("module", "M"), ("kind", "roc")])),
		("stacks", ids.map(|i| [("stack_id", i.to_str()), ("frame_ids_json", if (i == 1) "[1]" else "[1,2,${i.to_str()}]")])),
		("weights", ids.drop_first(1).map(|i| [("series", "cpu"), ("stack_id", i.to_str()), ("weight", if (i == 2) "402" else "1")])),
	]
	drawn = |inverted| {
		t = DrawFlame.tree(DrawFlame.indexed(data), "cpu", |s| s.weight, { fold: False, inverted })
		DrawFlame.layout({ left: t, right: t, dropped: 0, even: True, first: "", last: "" }, 0, "", "", { diff: False, inverted })
	}
	upside = drawn(True)
	blocks = upside.hits.keep_if(|h| h.id.is_empty())
	wide = |hits, depth| hits.fold(
		0.F64,
		|n, h| match h.reach {
			Within(p) if p.y0 == 0 - depth => n + (p.x1 - p.x0)
			_ => n
		},
	)
	blocks.map(|h| h.label) == ["594 calls too narrow to draw · ${Fmt.share(198 / 600)}"]
		and (wide(upside.hits, 1) - 1).abs() < 0.0001
		and upside.marks.len() == upside.hits.len() and upside.hits.len() < 8
		and ChartFrame.draw(upside, "", 600).svg.contains(">33% in 594 narrow calls<")
		and upside.about.contains("Callees are above callers.") and !upside.about.contains("Callers are")
		and drawn(False).about.contains("Callers are above callees.")
}
