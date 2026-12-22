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

	Indexed : { doc : Profile.Model, stack_ids : Dict(U64, U64), samples : List(Decode.Row) }

	indexed : Decode.Slice -> DrawFlame.Indexed
	indexed = |data| {
		frames = Decode.rows(data, "frames")
		stack_rows = Decode.rows(data, "stacks")
		frame_ids = Dict.from_list(frames.map_with_index(|r, i| (Decode.uint(r, "frame_id"), i)))
		stack_ids = Dict.from_list(stack_rows.map_with_index(|r, i| (Decode.uint(r, "stack_id"), i)))
		stacks = stack_rows.map(
			|r| {
				ids = (Scan.uints(Decode.text(r, "frame_ids_json").to_utf8(), 0).map_ok(|result| result.value)) ?? []
				ids.fold(
					[],
					|xs, id| match frame_ids.get(id) {
						Ok(index) => xs.append(index)
						Err(_) => xs
					},
				)
			},
		)
		{ doc: { ..Profile.empty, frames: frames.map(DrawFlame.frame), stacks }, stack_ids, samples: Decode.rows(data, "weights") }
	}

	tree : DrawFlame.Indexed, Str, (Decode.Row -> U64), Flame.Options -> Flame.Tree
	tree = |rows, series, weight_of, opts| {
		weights = rows.samples.fold(
			[],
			|xs, r| {
				key = Decode.text(r, "series")
				if !key.is_empty() and key != series {
					xs
				} else {
					match rows.stack_ids.get(Decode.uint(r, "stack_id")) {
						Ok(stack) => xs.append({ stack, weight: weight_of(r) })
						Err(_) => xs
					}
				}
			},
		)
		total = weights.fold(0.U64, |n, w| n + w.weight)
		Flame.tree(rows.doc, { key: series, unit: "", interval_ns: 0, weights, total }, opts)
	}

	Diff : { left : Flame.Tree, right : Flame.Tree, dropped : U64, even : Bool, first : Str, last : Str }
	Settings : { search : Str, fold : Bool, inverted : Bool, trim : Bool }

	common_prefix : List(U64), List(U64) -> List(U64)
	common_prefix = |a, b| {
		var $n = 0
		while $n < a.len() and $n < b.len() and a.get($n) == b.get($n) {
			$n = $n + 1
		}
		a.take_first($n)
	}

	## How many frames at the outer end of a stack belong to roc-star: down to
	## the last of its entry points, and the runtime frames that lead from there
	## to other code. At least one frame stays.
	harness : List(Profile.Frame), List(U64) -> U64
	harness = |frames, stack| {
		at = |i| match stack.get(i) {
			Ok(id) => frames.get(id) ?? DrawFlame.no_frame
			Err(_) => DrawFlame.no_frame
		}
		var $end = 0.U64
		var $i = 0.U64
		while $i < stack.len() {
			f = at($i)
			if f.kind == Platform and ["roc_star_run", "run_for_host!", "Target.run!"].contains(f.name) {
				$end = $i + 1
			}
			$i = $i + 1
		}
		if $end == 0 {
			return 0
		}
		var $after = $end
		while $after < stack.len() and at($after).kind == Runtime {
			$after = $after + 1
		}
		(if ($after < stack.len()) $after else $end).min(stack.len() - 1)
	}

	no_frame : Profile.Frame
	no_frame = { name: "?", mod_name: "", line: 0, kind: Unknown, inlined: False }

	Trimmed : { rows : DrawFlame.Indexed, dropped : U64, even : Bool, first : Str, last : Str }

	## The stacks without the harness around them. Each stack loses its own
	## harness frames, as one that began in the host has none, and then what all
	## of them have in common but for one frame. No weight is lost.
	trimmed_indexed : DrawFlame.Indexed, Bool, Str -> DrawFlame.Trimmed
	trimmed_indexed = |rows, diff, series| {
		shown = |r| diff or ["", series].contains(Decode.text(r, "series"))
		is_used = |r| shown(r) and (Decode.uint(r, "weight") > 0 or (diff and Decode.uint(r, "diff_weight") > 0))
		used = rows.samples.keep_if(is_used).keep_oks(
			|r| match rows.stack_ids.get(Decode.uint(r, "stack_id")) {
				Ok(i) => rows.doc.stacks.get(i).map_err(|_| Missing)
				Err(_) => Err(Missing)
			},
		)
		bare = |s| s.drop_first(DrawFlame.harness(rows.doc.frames, s))
		first_bare = bare(used.first() ?? [])
		common = used.fold(first_bare, |held, s| DrawFlame.common_prefix(held, bare(s)))
		prefix = common.take_first(common.len().max(1) - 1)
		cut = |s| {
			own = DrawFlame.harness(rows.doc.frames, s)
			if s.drop_first(own).take_first(prefix.len()) == prefix {
				own + prefix.len()
			} else {
				own
			}
		}
		most = used.fold({ n: 0.U64, stack: [] }, |held, s| if (cut(s) > held.n) { n: cut(s), stack: s } else held)
		if most.n == 0 {
			return { rows, dropped: 0, even: True, first: "", last: "" }
		}
		name = |i| Fmt.pretty_fn((rows.doc.frames.get(most.stack.get(i) ?? 0) ?? DrawFlame.no_frame).name)
		{
			rows: { ..rows, doc: { ..rows.doc, stacks: rows.doc.stacks.map(|s| s.drop_first(cut(s))) } },
			dropped: most.n,
			even: used.all(|s| cut(s) == most.n),
			first: name(0),
			last: name(most.n - 1),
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
			left: DrawFlame.tree(rows, "", |r| Decode.uint(r, "weight"), opts),
			right: DrawFlame.tree(rows, "", |r| Decode.uint(r, "diff_weight"), opts),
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
		Engine.state(
			initial,
			|cfg| {
				opts = cfg.signal().map(|s| { fold: s.fold, inverted: s.inverted })
				trim_on = cfg.signal().map(|s| s.trim)
				trees = { data: data.lift(), series: series.lift(), opts, trim_on }.Engine.Signal.map(
					|d| {
						raw = DrawFlame.indexed(d.data)
						# What it could trim is known when it is off too.
						able = DrawFlame.trimmed_indexed(raw, diff, d.series)
						trimmed = if d.trim_on and !d.opts.inverted {
							able
						} else {
							{ ..able, rows: raw }
						}
						if diff {
							{
								left: DrawFlame.tree(trimmed.rows, "", |r| Decode.uint(r, "weight"), d.opts),
								right: DrawFlame.tree(trimmed.rows, "", |r| Decode.uint(r, "diff_weight"), d.opts),
								dropped: trimmed.dropped,
								even: trimmed.even,
								first: trimmed.first,
								last: trimmed.last,
							}
						} else {
							t = DrawFlame.tree(trimmed.rows, d.series, |r| Decode.uint(r, "weight"), d.opts)
							{ left: t, right: t, dropped: trimmed.dropped, even: trimmed.even, first: trimmed.first, last: trimmed.last }
						}
					},
				)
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
				focused = data.lift().map2(
					selection.signal(),
					|doc, id| {
						key = DrawFlame.focus_key(id)
						frames = Decode.rows(doc, "frames")
						frames.find_first(|r| Decode.text(r, "frame_id") == key).map_ok(DrawFlame.frame_key) ?? key
					},
				)
				geometry = { trees, query, zoom, focused }.Engine.Signal.map(|d| DrawFlame.layout(d.trees, d.zoom, d.query, d.focused, diff))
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
								Html.p_s(
									trees.map2(cfg.signal(), |d, s| DrawFlame.trim_words({ dropped: d.dropped, even: d.even, first: d.first, last: d.last }, { inverted: s.inverted, on: s.trim })),
									[Engine.class("muted"), Engine.test_id("flame-trimmed")],
								),
								Html.p_s(
									trees.map2(
										query,
										|d, text| if text.is_empty() {
											""
										} else {
											"Matched ${Fmt.share(DrawFlame.matched(d.right, text))} of selected weight"
										},
									),
									[Engine.class("muted")],
								),
							],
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
									Engine.when(
										zoom.map(|z| z > 0),
										|| Html.button("Back to the whole stack", [Engine.class("chip")], Engine.handle(|_| [selection.set("")])),
										|| Engine.text(""),
									),
								],
							),
							|| Engine.text(""),
						),
						Engine.when(
							opts.map(|o| o.fold or !diff),
							|| Html.div(
								"",
								[
									if diff {
										Engine.text("")
									} else {
										Html.p_s({ trees, zoom, series: series.lift(), opts }.Engine.Signal.map(|d| DrawFlame.readout(d.trees.right, d.zoom, d.series, d.opts.inverted)), [Engine.class("suite-flame-readout"), Engine.test_id("flame-readout")])
									},
									Engine.when(
										opts.map(|o| o.fold),
										|| Html.p_s(
											{ data: data.lift(), series: series.lift() }.Engine.Signal.map(
												|d| if diff {
													DrawFlame.kept_weight
												} else {
													whole = DrawFlame.tree(DrawFlame.indexed(d.data), d.series, |r| Decode.uint(r, "weight"), { fold: False, inverted: False })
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
						Html.p(
							if diff {
								"Width is the selected case's share; colour is the change from the compared case. Select a box to zoom in."
							} else {
								"Select a box to zoom in."
							},
							"muted",
						),
						Engine.when(Engine.const(!diff), || DrawFlame.ranking(trees, focused, selection), || Engine.text("")),
					],
				)
			},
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

	## The whole name of the selected call, who called it, and what its share
	## is a share of. Boxes on a phone are too narrow for a name.
	readout : Flame.Tree, U64, Str, Bool -> Str
	readout = |tree_, node, series, inverted| {
		all = DrawFlame.amount(tree_.grand_total, series)
		if tree_.grand_total == 0 {
			""
		} else if node == 0 or node >= tree_.node_fn.len() {
			"Whole width: ${all}. ${if (inverted) "Callees are above callers." else "Callers are above callees."}"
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
	ranking : Signal(ctx, DrawFlame.Diff), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	ranking = |trees, focused, selection| {
		rows = trees.map(|d| DrawFlame.ranked(d.right))
		with_name = rows.map(|rs| rs.drop_if(|r| r.address))
		addresses = rows.map(|rs| rs.keep_if(|r| r.address))
		Engine.when(
			rows.map(|rs| !rs.is_empty()),
			|| Engine.element(
				"details",
				[Engine.class("suite-flame-ranking"), Engine.test_id("flame-ranking")],
				[
					Engine.element("summary", [Engine.test_id("flame-ranking-count")], [Engine.text_s(with_name.map(|rs| "Functions by share (${rs.len().to_str()})"))]),
					ranking_list(with_name, focused, selection),
					Engine.when(
						addresses.map(|rs| !rs.is_empty()),
						|| Engine.element(
							"details",
							[Engine.test_id("flame-addresses")],
							[
								Engine.element("summary", [Engine.test_id("flame-addresses-total")], [Engine.text_s(trees.map2(addresses, |d, rs| DrawFlame.nameless(d.right, rs.len())))]),
								ranking_list(addresses, focused, selection),
							],
						),
						|| Engine.text(""),
					),
				],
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
	## themes. At most half colour keeps the text at 4.5:1 or better.
	tint : Str, F64 -> Str
	tint = |color, percent| "color-mix(in srgb, ${color} ${Fmt.fixed(percent.min(50), 0)}%, var(--surface, var(--panel)))"

	layout : DrawFlame.Diff, U64, Str, Str, Bool -> Chart.Layout
	layout = |{ left, right, .. }, zoom, query, selected, diff| {
		if right.grand_total == 0 or (diff and left.grand_total == 0) {
			return ChartFrame.none(
				if diff {
					"A comparison needs recorded stack weights for both cases."
				} else {
					"No stack weights for this view."
				},
			)
		}
		rects = Flame.layout(right, zoom, 1 / 900)
		count = rects.fold(1.U64, |h, r| h.max(r.depth + 1))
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
			about: "${Fmt.plural(rects.len(), "function call", "function calls")} in ${Fmt.plural(count, "level", "levels")}, callers above callees. Width is the share of the recorded weight.",
			height: 22 * count,
			x: ChartFrame.hidden([0, 1]),
			y: ChartFrame.hidden([0, 0 - count.to_f64()]),
			marks: details.map(|d| d.cell),
			hits: details.map(|d| d.hit),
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
	l = DrawFlame.layout(diff, 0, "", "", True)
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
	tree_ = DrawFlame.tree(DrawFlame.indexed(data), "cpu", |r| Decode.uint(r, "weight"), { fold: False, inverted: False })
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
	built = |weights, fold| DrawFlame.tree(DrawFlame.indexed(page(weights)), "", |r| Decode.uint(r, "weight"), { fold, inverted: False })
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
		tree_ = DrawFlame.tree(trimmed.rows, series, |r| Decode.uint(r, "weight"), { fold: False, inverted: False })
		{ trimmed, total: tree_.grand_total, stacks: trimmed.rows.doc.stacks }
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
