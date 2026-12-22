import pf.Engine exposing [Elem, Signal]
import pf.Html
import Route
import Decode
import SqlView
import Fmt
import Outcome
import CheckPage
import ProfileView

SuiteView := [].{
	measurement : Decode.Row -> Str
	measurement = |meta| {
		metric = Decode.text(meta, "headline_metric")
		if metric == "instructions" and Decode.text(meta, "counter_verified") == "1" {
			scope = match Decode.text(meta, "counter_scope") {
				"process_user_kernel" => "process user + kernel"
				"thread_user_only" => "thread user space"
				_ => "scope unavailable"
			}
			"Hardware counter · ${Decode.text(meta, "counter_backend")} · ${scope}"
		} else {
			"Wall clock · affected by scheduling and system load"
		}
	}

	card_points : Decode.Slice, Decode.Row -> List(F64)
	card_points = |data, target| {
		id = Decode.text(target, "target_id")
		(section, metric) = match Decode.text(target, "kind") {
			"fuzz" => ("fuzz_points", "accepted")
			"model_explore" => ("model_points", "new_states")
			"solve" => ("solve_points", "conflicts")
			"bench_workload" => ("bench_points", "median")
			"bench_scenario" => ("bench_points", "median")
			"profile" => ("profile_points", "ns_median")
			_ => ("", "")
		}
		Decode.rows(data, section).keep_if(|row| Decode.text(row, "target_id") == id).fold(
			[],
			|ys, row|
				match Decode.number(row, metric) {
					Ok(n) => ys.append(n)
					Err(_) => ys
				},
		)
	}

	micro_for : Decode.Slice, Decode.Row -> Str
	micro_for = |data, target| {
		id = Decode.text(target, "target_id")
		kind = Decode.text(target, "kind")
		status_ = Decode.text(target, "status")
		stroke = SuiteView.color(Outcome.target(data, target).tone)
		if kind == "solve" {
			rows = Decode.rows(data, "solve_points").keep_if(|r| Decode.text(r, "target_id") == id and Decode.number(r, "conflicts").is_ok())
			best = rows.fold(
				{ hi_pct: 0.F64, hi_c: 0.F64 },
				|acc, r| {
					c = Decode.number(r, "conflicts") ?? 0
					b = Decode.number(r, "conflict_budget") ?? 0
					pct = if b > 0 {
						(c / b).min(1)
					} else {
						0
					}
					if pct > acc.hi_pct or (pct == acc.hi_pct and c > acc.hi_c) {
						{ hi_pct: pct, hi_c: c }
					} else {
						acc
					}
				},
			)
			if rows.is_empty() {
				return ""
			}
			fill_w = if best.hi_pct == 0 {
				0.F64
			} else {
				(best.hi_pct * 110).max(1).min(110)
			}
			bar_col = if best.hi_pct >= 1 {
				"var(--bad)"
			} else if best.hi_pct >= 0.75 {
				"var(--warnc)"
			} else {
				stroke
			}
			lbl = if best.hi_pct > 0 and best.hi_pct < 0.01 {
				"<1% of limit"
			} else if best.hi_pct > 0 {
				"${Fmt.fixed(best.hi_pct * 100, 0)}% of limit"
			} else {
				"${Fmt.compact(best.hi_c)} conflicts"
			}
			return "<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"Solver effort ${Fmt.xml(lbl)}\"><rect x=\"2\" y=\"6\" width=\"110\" height=\"6\" rx=\"3\" fill=\"var(--sel)\"/><rect x=\"2\" y=\"6\" width=\"${Fmt.fixed(fill_w, 1)}\" height=\"6\" rx=\"3\" fill=\"${bar_col}\"/><text x=\"2\" y=\"24\" fill=\"var(--muted)\" font-size=\"11\">${Fmt.xml(lbl)}</text></svg>"
		}
		if kind == "model_explore" {
			rows = Decode.rows(data, "model_points").keep_if(|r| Decode.text(r, "target_id") == id)
			ys = rows.fold(
				[],
				|acc, r| match Decode.number(r, "new_states") {
					Ok(n) => acc.append(n)
					Err(_) => acc
				},
			)
			if ys.is_empty() {
				return ""
			}
			hi = ys.fold(1.F64, |m, y| m.max(y))
			bw = (104 / ys.len().to_f64()).min(14).max(3)
			gap = 108 / ys.len().to_f64()
			bars = ys.map_with_index(
				|y, i| {
					h = if y == 0 {
						0.F64
					} else {
						(22 * y / hi).max(1)
					}
					x = 2 + i.to_f64() * gap
					"<rect x=\"${Fmt.fixed(x, 1)}\" y=\"${Fmt.fixed(25 - h, 1)}\" width=\"${Fmt.fixed(bw - 1, 1)}\" height=\"${Fmt.fixed(h, 1)}\" rx=\"1\" fill=\"var(--c0)\" opacity=\"0.85\"/>"
				},
			)
			wall = if status_ == "passed_bounded" {
				"<line x1=\"113\" y1=\"2\" x2=\"113\" y2=\"26\" stroke=\"var(--warnc)\" stroke-width=\"1.5\" stroke-dasharray=\"3 2\"/>"
			} else {
				""
			}
			return "<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"States found by depth\">${Str.join_with(bars, "")}${wall}</svg>"
		}
		if kind == "profile" {
			rows = Decode.rows(data, "profile_points").keep_if(|r| Decode.text(r, "target_id") == id)
			pts = rows.fold(
				[],
				|acc, r| match (Decode.number(r, "byte_len"), Decode.number(r, "ns_median")) {
					(Ok(bx), Ok(by)) => acc.append((bx, by))
					_ => acc
				},
			)
			if pts.is_empty() {
				return ""
			}
			max_x = pts.fold(1.F64, |m, (bx, _)| m.max(bx))
			max_y = pts.fold(1.F64, |m, (_, by)| m.max(by))
			dots = pts.map(
				|(bx, by)| {
					cx = 6 + 106 * bx / max_x
					cy = 24 - 20 * by / max_y
					"<circle cx=\"${Fmt.fixed(cx, 1)}\" cy=\"${Fmt.fixed(cy, 1)}\" r=\"2.2\" fill=\"var(--c0)\" opacity=\"0.8\"/>"
				},
			)
			return "<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"Profile input costs\"><line x1=\"4\" y1=\"25\" x2=\"116\" y2=\"25\" stroke=\"var(--line)\"/>${Str.join_with(dots, "")}</svg>"
		}
		ys = SuiteView.card_points(data, target)
		if ys.len() == 1 {
			v = ys.first() ?? 0
			return "<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"Measured value\"><rect x=\"2\" y=\"19\" width=\"110\" height=\"4\" rx=\"2\" fill=\"${stroke}\" opacity=\"0.45\"/><text x=\"2\" y=\"13\" fill=\"var(--ink)\" font-size=\"10\">${Fmt.xml(Fmt.compact(v))}</text></svg>"
		}
		SuiteView.micro_styled(ys, stroke)
	}

	micro_styled : List(F64), Str -> Str
	micro_styled = |ys, stroke| {
		max_ = ys.fold(0.F64, |hi, y| hi.max(y)).max(1)
		denominator = ys.len().max(2) - 1
		coords = ys.map_with_index(|y, i| "${(2 + i * 112 // denominator).to_str()},${((25 - 21 * y / max_).round_to_u64_try() ?? 0).to_str()}")
		if ys.len() < 2 {
			""
		} else {
			area = "2,25 ${Str.join_with(coords, " ")} 114,25"
			"<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"Recorded trend\"><polygon points=\"${area}\" fill=\"${stroke}\" opacity=\"0.12\"/><polyline points=\"${Str.join_with(coords, " ")}\" stroke=\"${stroke}\" fill=\"none\" stroke-width=\"1.8\"/></svg>"
		}
	}

	filters = [("", "All"), ("solve", "Proofs"), ("model", "Models"), ("fuzz", "Fuzzing"), ("trace_replay", "Traces"), ("bench", "Benchmarks"), ("profile", "Profiles")]

	target_href : Decode.Row, Str -> Str
	target_href = |row, key| Route.link(Route.target(Decode.text(row, "kind"), Decode.uint(row, "target_id")), key)

	color : Outcome.Tone -> Str
	color = |tone| match tone {
		Good => "var(--ok)"
		Caution => "var(--warnc)"
		Bad => "var(--bad)"
		Neutral => "var(--muted)"
	}

	group_of : Decode.Slice, Decode.Row -> Outcome.Group
	group_of = |data, row| Outcome.group({ status: Decode.text(row, "status"), reading: Outcome.target(data, row) })

	groups : List({ id : Outcome.Group, title : Str, one : Str, many : Str })
	groups = [
		{ id: Attention, title: "Failed or not finished", one: "needs attention", many: "need attention" },
		{ id: Running, title: "Running", one: "is still running", many: "are still running" },
		{ id: Limited, title: "Checked with limits", one: "has limits", many: "have limits" },
		{ id: Unrecorded, title: "Result not recorded", one: "has no recorded result", many: "have no recorded result" },
		{ id: Passed, title: "Passed", one: "passed", many: "passed" },
	]

	tally : Decode.Slice, List(Decode.Row) -> List({ title : Str, text : Str, count : U64, id : Outcome.Group })
	tally = |data, rows| {
		found = rows.map(|r| SuiteView.group_of(data, r))
		SuiteView.groups.map(
			|g| {
				count = found.keep_if(|x| x == g.id).len()
				{
					id: g.id,
					title: g.title,
					count,
					text: "${count.to_str()} ${
						if count == 1 {
							g.one
						} else {
							g.many
						}
					}",
				}
			},
		).keep_if(|g| g.count > 0)
	}

	## The first line of the report. It says "passed" only when every check did.
	headline : Decode.Slice, List(Decode.Row) -> Str
	headline = |data, rows| {
		if rows.is_empty() {
			return "No checks were recorded"
		}
		tallied = SuiteView.tally(data, rows)
		n = |id| tallied.find_first(|c| c.id == id).map_ok(|c| c.count) ?? 0
		checks = |count, one, many| "${count.to_str()} ${
			if count == 1 {
				"check ${one}"
			} else {
				"checks ${many}"
			}
		}"
		if n(Attention) > 0 {
			checks(n(Attention), "needs attention", "need attention")
		} else if n(Running) > 0 {
			"Checks are still running"
		} else if n(Unrecorded) > 0 {
			"${checks(n(Unrecorded), "has", "have")} no recorded result"
		} else if n(Limited) > 0 {
			"Nothing failed, but ${checks(n(Limited), "has limits", "have limits")}"
		} else {
			"Every check passed"
		}
	}

	counts : Decode.Slice, List(Decode.Row) -> Str
	counts = |data, rows| {
		all = SuiteView.tally(data, rows)
		if all.len() < 2 {
			""
		} else {
			Outcome.stop("Of ${rows.len().to_str()} checks, ${Str.join_with(all.map(|c| c.text), ", ")}")
		}
	}

	expect {
		row = |id, status, trust| [("target_id", id), ("kind", "model_explore"), ("status", status), ("trust_level", trust)]
		words = |rows| SuiteView.headline([("targets", rows)], rows)
		words([row("1", "passed_bounded", "full")]).starts_with("Nothing failed, but 1 check has limits")
			and words([row("1", "from_the_future", "full")]) == "1 check has no recorded result"
			and words([row("1", "finding", "full"), row("2", "error", "full")]) == "2 checks need attention"
	}

	## When, with what and how the recording was made.
	run_facts : Decode.Slice -> List((Str, Str))
	run_facts = |data| {
		meta = Decode.first(data, "run_meta")
		state = match Decode.text(meta, "status") {
			"running" => "Still running"
			"interrupted" => "Stopped before every check ran"
			"error" => "Ended early because of an error"
			_ => ""
		}
		[
			("Recorded", SuiteView.stamp(Decode.recorded(meta, "started_at_utc"))),
			("roc-star", Decode.recorded(meta, "platform_release")),
			("Roc", Decode.recorded(meta, "roc_version")),
			("Run", state),
		].drop_if(|(_, value)| value.is_empty())
	}

	## "2026-07-01T09:10:11.123Z" as "2026-07-01 09:10 UTC".
	stamp : Str -> Str
	stamp = |raw| {
		bytes = raw.to_utf8()
		if bytes.len() >= 16 and bytes.get(10) == Ok('T') and raw.ends_with("Z") {
			"${Str.from_utf8_lossy(bytes.take_first(10))} ${Str.from_utf8_lossy(bytes.sublist({ start: 11, len: 5 }))} UTC"
		} else {
			raw
		}
	}

	expect SuiteView.stamp("2026-07-01T09:10:11.123Z") == "2026-07-01 09:10 UTC" and SuiteView.stamp("Not recorded") == "Not recorded"

	## Recordings before 0.12 lack roc-star's version. Say so.
	expect {
		facts = SuiteView.run_facts([("run_meta", [[("started_at_utc", "2026-07-01T09:10:11Z"), ("roc_version", "0.1.0"), ("status", "interrupted")]])])
		facts.contains(("roc-star", "Not recorded")) and facts.contains(("Run", "Stopped before every check ran"))
	}

	row_time : Decode.Row -> Str
	row_time = |row| {
		if ["pending", "running"].contains(Decode.text(row, "status")) {
			return ""
		}
		match Decode.number(row, "duration_ms") {
			Ok(ms) => CheckPage.duration(ms)
			Err(_) => ""
		}
	}

	## The share of the run each check took, in the order they ran.
	timeline : Decode.Slice, List(Decode.Row), Str -> Str
	timeline = |data, rows, token| {
		timed = rows.fold(
			[],
			|acc, row| match Decode.number(row, "duration_ms") {
				Ok(ms) => if ms > 0 {
					acc.append({ row, ms })
				} else {
					acc
				}
				Err(_) => acc
			},
		)
		total = timed.fold(0.F64, |sum, t| sum + t.ms)
		if timed.len() < 2 or total <= 0 {
			return ""
		}
		# Every check stays wide enough to see and to click.
		least = (776 / timed.len().to_f64() / 2).min(8)
		spare = 776 - least * timed.len().to_f64()
		drawn = timed.fold(
			{ x: 0.F64, parts: [] },
			|acc, t| {
				width = least + t.ms / total * spare
				name = Fmt.xml("${Decode.text(t.row, "name")}: ${CheckPage.duration(t.ms)}, ${Outcome.target(data, t.row).badge.with_ascii_lowercased()}")
				part = "<a href=\"${Fmt.xml(SuiteView.target_href(t.row, token))}\" aria-label=\"${name}\"><rect x=\"${Fmt.fixed(acc.x, 2)}\" y=\"0\" width=\"${Fmt.fixed((width - 1).max(1), 2)}\" height=\"10\" fill=\"${SuiteView.color(Outcome.target(data, t.row).tone)}\"><title>${name}</title></rect></a>"
				{ x: acc.x + width, parts: acc.parts.append(part) }
			},
		)
		"<p class=\"suite-timeline-label\">Time taken by each check, in the order they ran · ${CheckPage.duration(total)} in total</p><svg class=\"suite-svg\" viewBox=\"0 0 776 10\" preserveAspectRatio=\"none\" role=\"group\" aria-label=\"Time taken by each check\">${Str.join_with(drawn.parts, "")}</svg>"
	}

	check_row : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, Str) -> Elem(ctx)
	check_row = |data, item, token| {
		reading = data.map2(item, Outcome.target)
		limit = data.map2(item, Outcome.limit_beside_failure)
		Engine.element(
			"a",
			[Engine.attr_s("href", item.map2(token, SuiteView.target_href)), Engine.class_s(reading.map(|r| "suite-target ${Outcome.tone_class(r.tone)}")), Engine.test_id("suite-target")],
			[
				Html.div(
					"suite-target-identity",
					[
						Html.span_s(item.map(|row| Decode.text(row, "name")), [Engine.class("suite-target-name")]),
						Html.span_s(
							data.map2(
								item,
								|doc, row| {
									kind = Outcome.kind_name(Outcome.kind_of(doc, row))
									module_ = Decode.text(row, "module_hint")
									measured = ProfileView.overview_line(doc, Decode.text(row, "target_id"))
									Str.join_with([kind, module_, measured].drop_if(Str.is_empty), " · ")
								},
							),
							[Engine.class("suite-kind")],
						),
					],
				),
				CheckPage.badge(reading),
				Engine.element(
					"span",
					[Engine.class("suite-summary"), Engine.test_id("suite-reason")],
					[
						CheckPage.rich(reading.map(|r| r.sentence)),
						Engine.when(limit.map(|text| !text.is_empty()), || Engine.element("span", [Engine.class("check-limit")], [CheckPage.rich(limit)]), || Engine.text("")),
					],
				),
				Html.unsafe_html(
					"span",
					[
						Engine.class("suite-micro-box"),
						Engine.attr_s(
							"title",
							item.map(
								|r| match Decode.text(r, "kind") {
									"fuzz" => "Inputs kept as the check went on"
									"model_explore" => "New states at each distance from the start"
									"solve" => "The most of the work limit any claim used"
									"profile" => "Median time by input size"
									"bench_workload" | "bench_scenario" => "Median cost by case"
									_ => ""
								},
							),
						),
					],
					data.map2(item, SuiteView.micro_for),
				),
				Html.span_s(item.map(SuiteView.row_time), [Engine.class("suite-duration")]),
			],
		)
	}

	## The limits of the whole run. They matter only if something was measured.
	run_gaps : Decode.Slice, List(Decode.Row) -> List(Str)
	run_gaps = |data, rows| if rows.any(|r| Outcome.measures(Decode.text(r, "kind"))) {
		Outcome.run_limits(data).map(|l| l.text)
	} else {
		[]
	}

	Gap : { row : Decode.Row, items : List(Str) }

	gaps : Decode.Slice, List(Decode.Row) -> List(SuiteView.Gap)
	gaps = |data, rows| rows.map(|row| { row, items: Outcome.unchecked(data, row) }).keep_if(|g| !g.items.is_empty() and !["pending", "running"].contains(Decode.text(g.row, "status")))

	## The one place that lists what this run left out.
	not_checked : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	not_checked = |data, inventory, token| {
		all = data.map2(inventory, SuiteView.gaps)
		run_wide = data.map2(inventory, SuiteView.run_gaps)
		Engine.element(
			"section",
			[Engine.class("suite-panel suite-gaps"), Engine.test_id("suite-unchecked")],
			[
				Html.h2("What was not checked", ""),
				Engine.when(
					all.map2(run_wide, |gs, run| gs.is_empty() and run.is_empty()),
					|| Html.p_s(
						data.map(
							|d| if Decode.text(Decode.first(d, "run_meta"), "status") == "running" {
								"The run has not finished."
							} else {
								"The recording lists nothing that was left out."
							},
						),
						[],
					),
					|| Engine.element(
						"dl",
						[],
						[
							Engine.when(
								run_wide.map(|run| !run.is_empty()),
								|| Html.div(
									"suite-gap",
									[
										Engine.element("dt", [], [Engine.text("Every benchmark and profile")]),
										Engine.each(run_wide.map(|run| Engine.Rows.by_position(run)), |gap| Engine.element("dd", [], [Engine.text_s(gap.item())])),
									],
								),
								|| Engine.text(""),
							),
							Engine.each(
								all.map(|gs| Engine.Rows.distinct(gs, |g| Decode.text(g.row, "target_id"))),
								|entry| Html.div(
									"suite-gap",
									[
										Engine.element(
											"dt",
											[],
											[
												Engine.element("a", [Engine.attr_s("href", entry.item().map2(token.lift_row(), |g, key| SuiteView.target_href(g.row, key)))], [Engine.text_s(entry.field(|g| Decode.text(g.row, "name")))]),
												Html.span_s(entry.item().map2(data.lift_row(), |g, d| Outcome.kind_name(Outcome.kind_of(d, g.row))), [Engine.class("suite-kind")]),
											],
										),
										Engine.each(entry.field(|g| Engine.Rows.by_position(g.items)), |gap| Engine.element("dd", [], [CheckPage.rich(gap.item())])),
									],
								),
							),
						],
					),
				),
			],
		)
	}

	matrix : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	matrix = |data, inventory, token| {
		modules = inventory.map(
			|rows| {
				named = rows.fold(
					[],
					|seen, row| {
						name = Decode.text(row, "module_hint")
						if name.is_empty() or seen.contains(name) {
							seen
						} else {
							seen.append(name)
						}
					},
				)
				has_unassigned = rows.any(|r| Decode.text(r, "module_hint").is_empty())
				if has_unassigned and !named.is_empty() {
					named.append("")
				} else {
					named
				}
			},
		)
		debug_off = data.map(|d| Decode.text(Decode.first(d, "run_meta"), "debug_info") == "0")
		columns = SuiteView.filters.drop_first(1).keep_if(|(kind, _)| kind != "trace_replay")
		Html.div(
			"suite-panel",
			[
				Html.h2("What each module is checked with", ""),
				Engine.when(
					modules.map(|names| !names.is_empty()),
					|| Html.p("A dot means the module has no check of that kind.", "muted"),
					|| Engine.text(""),
				),
				Engine.when(
					modules.map(|names| names.is_empty()),
					|| Html.p_s(
						debug_off.map(
							|off| if off {
								"No Roc module names were captured because debug symbols were off. Rebuild with --debug to map checks to modules."
							} else {
								"This run has no recorded module associations."
							},
						),
						[Engine.class("muted")],
					),
					|| {
						Html.div(
							"suite-table-wrap",
							[
								Engine.element(
									"table",
									[Engine.class("suite-table")],
									[
										Engine.element("thead", [], [Engine.element("tr", [], [Engine.element("th", [], [Engine.text("Module")])].concat(columns.map(|(_, label)| Engine.element("th", [], [Engine.text(label)]))))]),
										Engine.element(
											"tbody",
											[],
											[
												Engine.each(
													modules.map(|xs| Engine.Rows.distinct(xs, |name| name)),
													|module_| {
														name = module_.field(|value| value)
														entries = inventory.lift_row().map2(
															name,
															|rows, current| rows.keep_if(
																|r| {
																	Decode.text(r, "module_hint") == current
																},
															),
														)
														Engine.element(
															"tr",
															[],
															[
																Engine.element(
																	"th",
																	[Engine.attr("scope", "row")],
																	[
																		Engine.text_s(
																			name.map(
																				|hint| if hint.is_empty() {
																					"No module"
																				} else {
																					hint
																				},
																			),
																		),
																	],
																),
															].concat(
																columns.map(
																	|(kind, _)| {
																		matching = entries.map(|rows| rows.keep_if(|r| Decode.text(r, "kind").starts_with(kind)))
																		Engine.element(
																			"td",
																			[],
																			[
																				Engine.when(matching.map(|rows| rows.is_empty()), || Engine.element("span", [Engine.class("muted"), Engine.attr("aria-label", "No check")], [Engine.text("·")]), || Engine.text("")),
																				Engine.each(
																					matching.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "target_id"))),
																					|target| {
																						item = target.field(|r| r)
																						Engine.element(
																							"a",
																							[Engine.class("suite-matrix-check"), Engine.attr_s("href", item.map2(token.lift_row().lift_row(), SuiteView.target_href)), Engine.attr_s("aria-label", data.lift_row().lift_row().map2(item, |d, r| "${Decode.text(r, "name")}: ${Outcome.target(d, r).badge}"))],
																							[
																								Engine.element("span", [Engine.class_s(data.lift_row().lift_row().map2(item, |d, r| "suite-dot ${Outcome.tone_class(Outcome.target(d, r).tone)}")), Engine.attr("aria-hidden", "true")], []),
																								Engine.text_s(item.map(|r| Decode.text(r, "name"))),
																								Html.span_s(data.lift_row().lift_row().map2(item, |d, r| Outcome.target(d, r).badge), [Engine.class("suite-kind")]),
																							],
																						)
																					},
																				),
																			],
																		)
																	},
																),
															),
														)
													},
												),
											],
										),
									],
								),
							],
						)
					},
				),
			],
		)
	}

	link_label : Str -> Str
	link_label = |kind| match kind {
		"fuzz_to_profile" => "Profiles the inputs that fuzzing found"
		"fuzz_to_bench" => "Measures the inputs that fuzzing found"
		"solve_to_fuzz" => "Fuzzing also tries the solver's examples"
		"model_to_fuzz" => "Fuzzing follows the same model"
		"mutants_to_spec" => "Deliberate faults test this check"
		"symbolic_to_model" => "Proves rules of the same model"
		_ => kind.replace_each("_", " ")
	}

	resolve_link : Decode.Slice, List(Decode.Row), Str, Str -> { name : Str, href : Str }
	resolve_link = |data, rows, tid, key| match rows.find_first(|t| Decode.text(t, "target_id") == tid) {
		Ok(t) => {
			kind = Outcome.kind_name(Outcome.kind_of(data, t))
			{ name: "${Decode.text(t, "name")} (${kind})", href: SuiteView.target_href(t, key) }
		}
		Err(_) => { name: tid, href: "" }
	}

	link_note : Str -> Str
	link_note = |note| if note == "1 witness" {
		"1 shared input"
	} else {
		note.replace_each(" witnesses", " shared inputs")
	}

	link_cell : Signal(ctx, { name : Str, href : Str }) -> Elem(ctx)
	link_cell = |info| Engine.when(
		info.map(|x| !x.href.is_empty()),
		|| Engine.element("a", [Engine.class("suite-matrix-check"), Engine.attr_s("href", info.map(|x| x.href))], [Engine.text_s(info.map(|x| x.name))]),
		|| Engine.text_s(info.map(|x| x.name)),
	)

	related_evidence : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	related_evidence = |data, inventory, shown, token| {
		links = data.map2(
			shown,
			|d, rows| {
				all = Decode.rows(d, "evidence_links")
				if all.is_empty() {
					return []
				}
				ids = rows.fold(Set.empty(), |seen, row| seen.insert(Decode.text(row, "target_id")))
				all.keep_if(|r| ids.contains(Decode.text(r, "from_target_id")) or ids.contains(Decode.text(r, "to_target_id")))
			},
		)
		Engine.when(
			links.map(|ls| !ls.is_empty()),
			|| Html.div(
				"suite-panel suite-group",
				[
					Html.h2("Checks that belong together", ""),
					Html.div(
						"suite-table-wrap",
						[
							Engine.element(
								"table",
								[Engine.class("suite-table")],
								[
									Engine.element(
										"thead",
										[],
										[
											Engine.element(
												"tr",
												[],
												[
													Engine.element("th", [], [Engine.text("From")]),
													Engine.element("th", [], [Engine.text("To")]),
													Engine.element("th", [], [Engine.text("How")]),
													Engine.element("th", [], [Engine.text("Note")]),
												],
											),
										],
									),
									Engine.element(
										"tbody",
										[],
										[
											Engine.each(
												links.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "link_id"))),
												|entry| {
													row = entry.field(|r| r)
													from_info = { doc: data.lift_row(), row, rows: inventory.lift_row(), key: token.lift_row() }.Engine.Signal.map(|x| SuiteView.resolve_link(x.doc, x.rows, Decode.text(x.row, "from_target_id"), x.key))
													to_info = { doc: data.lift_row(), row, rows: inventory.lift_row(), key: token.lift_row() }.Engine.Signal.map(|x| SuiteView.resolve_link(x.doc, x.rows, Decode.text(x.row, "to_target_id"), x.key))
													Engine.element(
														"tr",
														[],
														[
															Engine.element("td", [], [SuiteView.link_cell(from_info)]),
															Engine.element("td", [], [SuiteView.link_cell(to_info)]),
															Engine.element("td", [], [Engine.text_s(row.map(|r| SuiteView.link_label(Decode.text(r, "link_kind"))))]),
															Engine.element("td", [], [Engine.text_s(row.map(|r| SuiteView.link_note(Decode.text(r, "note"))))]),
														],
													)
												},
											),
										],
									),
								],
							),
						],
					),
				],
			),
			|| Engine.text(""),
		)
	}

	outcomes = SuiteView.groups.map(|g| g.title)

	fold_case : Str -> Str
	fold_case = |s| Str.from_utf8_lossy(
		s.to_utf8().map(
			|b| if b >= 'A' and b <= 'Z' {
				b + 32
			} else {
				b
			},
		),
	)

	visible : Decode.Slice, List(Decode.Row), Str, Str, Str -> List(Decode.Row)
	visible = |data, rows, kind, outcome, query| {
		needle = SuiteView.fold_case(query.trim())
		rows.keep_if(
			|r|
				(kind.is_empty() or Outcome.kind_of(data, r).starts_with(kind))
					and (outcome == "All results" or SuiteView.groups.any(|g| g.title == outcome and g.id == SuiteView.group_of(data, r)))
					and (needle.is_empty()
						or SuiteView.fold_case(Decode.text(r, "name")).contains(needle)
						or SuiteView.fold_case(Decode.text(r, "module_hint")).contains(needle)),
		)
	}

	command_line : Signal(ctx, Str) -> Elem(ctx)
	command_line = |command| Html.div(
		"suite-command",
		[
			Engine.element("span", [Engine.class("suite-kind")], [Engine.text("Command")]),
			Engine.when(
				command.map(|c| c.is_empty()),
				|| Engine.text("Not recorded"),
				|| Engine.element("code", [Engine.test_id("suite-command")], [Engine.text_s(command)]),
			),
		],
	)

	Panel : { tab : Str, filter : Str, outcome : Str, query : Str }

	initial : SuiteView.Panel
	initial = { tab: "checks", filter: "", outcome: "All results", query: "" }

	overview_tab : Route.Page -> Str
	overview_tab = |page| match page {
		Modules => "coverage"
		Sql => "sql"
		_ => "checks"
	}

	overview_tab_link : Route.Page, Str, Signal(ctx, Str), Signal(ctx, Str), Str, (Route.Location -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	overview_tab_link = |page, id, active_tab, token, label, go| {
		href = token.map(|tok| Route.link(page, tok))
		Engine.element(
			"a",
			[
				Engine.attr_s("href", href),
				Engine.attr_presence(
					"aria-current",
					active_tab.map(
						|t| if t == id {
							Present("page")
						} else {
							Absent
						},
					),
				),
				Engine.class_s(
					active_tab.map(
						|t| if t == id {
							"tab active"
						} else {
							"tab"
						},
					),
				),
				Engine.on_click(
					Engine.handle_by(
						href,
						|url, click| if click.ctrl or click.meta or click.shift or click.alt {
							[]
						} else {
							go(Route.parse(url))
						},
					),
				),
			],
			[Engine.text(label)],
		)
	}

	overview : Signal(ctx, Decode.Slice), Signal(ctx, Route.Location), Engine.State(ctx, SuiteView.Panel), Str, (Route.Location -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	overview = |data, location, panel, shortcut, go| {
		inventory = data.map(|d| Decode.rows(d, "targets"))
		token = location.map(|loc| loc.token)
		active_tab = location.map(|loc| SuiteView.overview_tab(loc.page))
		state = panel.signal()
		shown = { data, inventory, state }.Engine.Signal.map(|v| SuiteView.visible(v.data, v.inventory, v.state.filter, v.state.outcome, v.state.query))
		Html.div(
			"suite-hub",
			[
				Engine.element(
					"header",
					[Engine.class("suite-run-heading")],
					[
						Engine.element("h1", [Engine.test_id("suite-title")], [Engine.text_s(data.map2(inventory, SuiteView.headline))]),
						Html.p_s(data.map2(inventory, SuiteView.counts), [Engine.class("suite-takeaway"), Engine.test_id("suite-counts")]),
						CheckPage.facts(data.map(SuiteView.run_facts)),
						SuiteView.command_line(data.map(|d| Decode.text(Decode.first(d, "run_meta"), "command"))),
					],
				),
				Engine.element(
					"nav",
					[Engine.class("tabs suite-lens-tabs"), Engine.attr("aria-label", "Report pages")],
					[
						SuiteView.overview_tab_link(Suite, "checks", active_tab, token, "Checks", go),
						SuiteView.overview_tab_link(Modules, "coverage", active_tab, token, "By module", go),
						SuiteView.overview_tab_link(Sql, "sql", active_tab, token, "Query with SQL", go),
					],
				),
				Engine.switch(
					active_tab,
					["checks", "coverage", "sql"],
					|tab| if tab == "sql" {
						SqlView.view(token, shortcut)
					} else if tab == "coverage" {
						SuiteView.matrix(data, inventory, token)
					} else {
						Html.div(
							"suite-checks",
							[
								Html.unsafe_html("div", [Engine.class("suite-timeline")], { data, inventory, token }.Engine.Signal.map(|v| SuiteView.timeline(v.data, v.inventory, v.token))),
								Engine.when(
									inventory.map(|all| all.len() > 2),
									|| Html.div(
										"suite-check-tools",
										[
											Html.div(
												"suite-filters",
												SuiteView.filters.map(
													|(kind, label)| Engine.when(
														data.map2(inventory, |d, all| kind.is_empty() or all.any(|r| Outcome.kind_of(d, r).starts_with(kind))),
														|| Html.button(
															label,
															[
																Engine.class_s(
																	state.map(
																		|s| if s.filter == kind {
																			"active"
																		} else {
																			""
																		},
																	),
																),
																Engine.attr_s(
																	"aria-pressed",
																	state.map(
																		|s| if s.filter == kind {
																			"true"
																		} else {
																			"false"
																		},
																	),
																),
															],
															panel.update(|s| { ..s, filter: kind }),
														),
														|| Engine.text(""),
													),
												),
											),
											Html.select(
												Engine.const("Filter by result"),
												state.map(|s| s.outcome),
												Engine.const(Engine.Rows.distinct(SuiteView.outcomes.prepend("All results"), |v| v)),
												{ key: |v| v, label: |v| v },
												[Engine.class("suite-outcome"), Engine.test_id("suite-outcome")],
												panel.set_value(
													|s, event| match event {
														Chose(outcome) => { ..s, outcome }
														NotOffered => s
													},
												),
											),
											Html.text_input(
												Engine.const("Search checks by name or module"),
												"search",
												state.map(|s| s.query),
												[
													Engine.class("suite-search"),
													Engine.test_id("suite-search"),
													Engine.attr("placeholder", "Search name or module"),
												],
												panel.set_value(|s, query| { ..s, query }),
											),
											Html.span_s(
												shown.map2(inventory, |rows, all| "${rows.len().to_str()} of ${all.len().to_str()}"),
												[
													Engine.class("suite-match-count"),
													Engine.test_id("suite-match-count"),
													Engine.attr("role", "status"),
												],
											),
											Engine.when(
												state.map(|s| s != SuiteView.initial),
												|| Html.button(
													"Reset filters",
													[
														Engine.class("suite-reset"),
														Engine.test_id("suite-reset"),
													],
													panel.update(|_| SuiteView.initial),
												),
												|| Engine.text(""),
											),
										],
									),
									|| Engine.text(""),
								),
								Engine.when(shown.map2(inventory, |rows, all| rows.is_empty() and !all.is_empty()), || Html.p("No checks match these filters.", "muted"), || Engine.text("")),
								Html.div(
									"",
									SuiteView.groups.map(
										|g| {
											rows = data.map2(shown, |d, all| all.keep_if(|row| SuiteView.group_of(d, row) == g.id))
											Engine.when(
												rows.map(|rs| !rs.is_empty()),
												|| Html.div(
													"suite-group",
													[
														Engine.element("h2", [], [Engine.text_s(rows.map(|rs| "${g.title} (${rs.len().to_str()})"))]),
														Html.div(
															"suite-ledger",
															[
																Engine.each(rows.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "target_id"))), |r| SuiteView.check_row(data.lift_row(), r.field(|row| row), token.lift_row())),
															],
														),
													],
												),
												|| Engine.text(""),
											)
										},
									),
								),
								SuiteView.not_checked(data, inventory, token),
								SuiteView.related_evidence(data, inventory, shown, token),
							],
						)
					},
				),

			],
		)
	}
}
