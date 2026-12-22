import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import Fmt
import Live
import Route

ProbeView := [].{
	Mode : [Bench, Profile]
	Post : [Idle, Send(Str, Str)]

	## `problem` is why the last refresh failed, `failures` how often in a row
	## and `wait` the seconds until the next try.
	State : { data : Decode.Slice, problem : Str, failures : U64, wait : U64, refresh : U64, sizes : Str, serial : U64, post : ProbeView.Post, submitting : Bool, message : Str }

	blank : ProbeView.State
	blank = { data: [], problem: "", failures: 0, wait: 0, refresh: 0, sizes: "", serial: 0, post: Idle, submitting: False, message: "" }

	bench : Signal(ctx, Str), Signal(ctx, U64), Signal(ctx, Bool), ({} -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	bench = |token, id, is_scenario, refreshed| Engine.state(
		ProbeView.blank,
		|state| ProbeView.view(Bench, state, token.lift(), id.lift(), is_scenario.lift(), Engine.const([]), Engine.const(0), refreshed),
	)

	## The state is the profile's own: the plot offers the same measurement
	## beside the inputs that are chosen there.
	profile : Engine.State(ctx, ProbeView.State), Signal(ctx, Str), Signal(ctx, U64), Signal(ctx, List(U64)), Signal(ctx, U64) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	profile = |state, token, id, witnesses, selected| ProbeView.view(Profile, state, token, id, Engine.const(False), witnesses, selected, |_| [])

	enabled : Decode.Slice -> Bool
	enabled = |data| Decode.uint(Decode.first(data, "live"), "enabled") == 1

	busy : Decode.Slice -> Bool
	busy = |data| Decode.uint(Decode.first(data, "live"), "busy") == 1

	pending : Decode.Row -> Bool
	pending = |r| ["pending", "queued", "running", "cancelling"].contains(Decode.text(r, "status"))

	completed : Decode.Row -> Bool
	completed = |r| ["completed", "done", "verified", "passed", "succeeded", "failed", "cancelled", "error"].contains(Decode.text(r, "status"))

	changed : Decode.Slice, Decode.Slice -> Bool
	changed = |old, current| {
		seen = Decode.rows(old, "probes")
		Decode.rows(current, "probes").any(
			|p| ProbeView.completed(p) and !seen.any(|q|
				Decode.text(q, "probe_id") == Decode.text(p, "probe_id") and Decode.text(q, "status") == Decode.text(p, "status")),
		)
	}

	view : ProbeView.Mode, Engine.State(ctx, ProbeView.State), Signal(ctx, Str), Signal(ctx, U64), Signal(ctx, Bool), Signal(ctx, List(U64)), Signal(ctx, U64), ({} -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |mode, state, token, target, is_scenario, witnesses, selected, refreshed| {
		control = state.signal()
		api_token = token
		id = target
		query = { token: api_token, target: id, revision: control.map(|s| s.refresh) }.Engine.Signal
		post = { token: api_token, post: control.map(|s| s.post), serial: control.map(|s| s.serial) }.Engine.Signal
		records = control.map(|s| Decode.rows(s.data, "probes"))
		current = { id, witnesses, is_scenario }.Engine.Signal
		Html.div(
			"",
			[
				Engine.keep_current(
					query,
					|r| if r.target == 0 {
						[]
					} else {
						[Api.get(r.token, "/api/probes?target=${r.target.to_str()}")]
					},
					Engine.react_by(
						control,
						|held, _, answer| match ProbeView.decoded(answer) {
							Ok(data) => if held.refresh > 0 and ProbeView.changed(held.data, data) {
								refreshed({})
							} else {
								[]
							}
							Err(_) => []
						},
					).also(state.on_result(|held, _, result| ProbeView.answered(held, ProbeView.decoded(result)))),
				),
				Engine.keep_current(
					post,
					|r| match r.post {
						Idle => []
						Send(url, body) => [Api.post_json(r.token, url, body)]
					},
					state.on_result(
						|held, _, result| {
							message = match Api.answer(result) {
								Ok(_) => "Measurement request accepted."
								Err(why) => why
							}
							{ ..held, submitting: False, message, refresh: held.refresh + 1, post: Idle }
						},
					),
				),
				Engine.when(control.map(|s| ProbeView.enabled(s.data) or s.failures > 0), || Engine.watch(Engine.const({}), |_| [Engine.interval(1000)], state.on_result(|held, _, _| ProbeView.tick(held))), || Engine.text("")),
				Engine.when(control.map(|s| s.failures > 0), || Html.p_s(control.map(ProbeView.trouble), [Engine.class("banner warn"), Engine.attr("role", "status"), Engine.test_id("probe-problem")]), || Engine.text("")),
				Engine.when(
					control.map(|s| ProbeView.enabled(s.data) or !Decode.rows(s.data, "probes").is_empty()),
					|| Html.section(
						"Supplemental measurements",
						"suite-panel",
						[
							Html.h3("Supplemental measurements", ""),
							# Nothing to send here while inputs are chosen: that button is with them.
							Engine.when(control.map2(current, |s, r| ProbeView.enabled(s.data) and (mode == Bench or !r.witnesses.is_empty())), || ProbeView.form(mode, current, state), || Engine.text("")),
							Html.p_s(control.map(|s| s.message), [Engine.class("muted"), Engine.test_id("probe-message")]),
							Engine.when(selected.map(|probe| mode == Profile and probe > 0), || Engine.element("a", [Engine.attr_s("href", api_token.map2(id, |key, n| Route.link(Profile(n), key)))], [Engine.text("Show original profile")]), || Engine.text("")),
							Engine.each(
								records.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "probe_id"))),
								|r| {
									info = r.field(|row| row)
									href = { token: api_token.lift_row(), row: info }.Engine.Signal.map(|entry| Route.profile_probe(Decode.uint(entry.row, "target_id"), Decode.uint(entry.row, "probe_id"), entry.token))
									live = control.lift_row().map(|s| ProbeView.enabled(s.data))
									Html.div(
										"toolbar",
										[
											Html.span_s(info.map(|row| "Measurement ${Decode.text(row, "probe_id")} · ${Decode.text(row, "status")}"), [Engine.class("mono")]),
											Html.span_s(info.map(|row| Decode.text(row, "summary")), [Engine.class("muted")]),
											Engine.when(
												info.map2(live, |row, attached| attached and ProbeView.pending(row)),
												||
													Html.button("Cancel", [], state.lift_row().update_by(info, |held, row| ProbeView.send(held, "/api/bench/cancel", "{\"id\":${Decode.uint(row, "probe_id").to_str()}}"))),
												|| Engine.text(""),
											),
											Engine.when(
												info.map2(selected.lift_row(), |row, shown| mode == Profile and ["completed", "done", "verified", "passed", "succeeded"].contains(Decode.text(row, "status")) and Decode.uint(row, "probe_id") != shown),
												|| Engine.element("a", [Engine.attr_s("href", href)], [Engine.text("Open profile")]),
												|| Engine.text(""),
											),
										],
									)
								},
							),
						],
					),
					|| Engine.text(""),
				),
			],
		)
	}

	decoded : Try(Engine.Response, Engine.HttpFailure) -> Try(Decode.Slice, Str)
	decoded = |answer| match Api.answer(answer) {
		Ok(body) => Decode.slice(body)
		Err(why) => Err(why)
	}

	## A failed refresh keeps the last good answer and is tried again, a
	## little later each time.
	answered : ProbeView.State, Try(Decode.Slice, Str) -> ProbeView.State
	answered = |held, answer| match answer {
		Ok(data) => { ..held, data, problem: "", failures: 0, wait: 0 }
		Err(why) => {
			failures = held.failures + 1
			{
				..held,
				problem: why,
				failures,
				wait: if failures > 4 {
					30
				} else {
					U64.pow(2, failures)
				},
			}
		}
	}

	## Once a second: count down to a retry, or ask again while work runs.
	tick : ProbeView.State -> ProbeView.State
	tick = |held| if held.wait > 1 {
		{ ..held, wait: held.wait - 1 }
	} else if held.wait == 1 or (held.failures == 0 and (ProbeView.busy(held.data) or Decode.rows(held.data, "probes").any(ProbeView.pending))) {
		{ ..held, wait: 0, refresh: held.refresh + 1 }
	} else {
		held
	}

	trouble : ProbeView.State -> Str
	trouble = |held| "${
		if held.data.is_empty() {
			"Could not load the measurements of this target"
		} else {
			"Could not refresh. The last answer is shown"
		}
	}. ${held.problem} ${
		if held.wait > 0 {
			"Trying again in ${held.wait.to_str()} s."
		} else {
			"Trying again now."
		}
	}"

	send : ProbeView.State, Str, Str -> ProbeView.State
	send = |state, url, body| { ..state, post: Send(url, body), serial: state.serial + 1, submitting: True, message: "Sending measurement request…" }

	## The server takes no more inputs than this in one measurement.
	most : U64
	most = 64

	form : ProbeView.Mode, Signal(ctx, { id : U64, witnesses : List(U64), is_scenario : Bool }), Engine.State(ctx, ProbeView.State) -> Elem(ctx)
	form = |mode, current, state| {
		signal = state.signal()
		disabled = signal.map2(current, |s, r| s.submitting or ProbeView.busy(s.data) or (mode == Profile and (r.witnesses.is_empty() or r.witnesses.len() > ProbeView.most)))
		btn_label = current.map(
			|r| if mode == Bench {
				if r.is_scenario {
					"Re-measure scenario"
				} else {
					"Measure workload"
				}
			} else if r.witnesses.len() > ProbeView.most {
				"Choose ${ProbeView.most.to_str()} inputs or fewer"
			} else {
				"Profile ${Fmt.plural(r.witnesses.len(), "selected input", "selected inputs")}"
			},
		)
		Html.div(
			"toolbar",
			[
				Engine.when(current.map(|r| mode == Bench and !r.is_scenario), || Html.text_input(Engine.const("Benchmark sizes"), Text, signal.map(|s| s.sizes), [Engine.attr("placeholder", "Use declared sizes")], state.set_value(|s, sizes| { ..s, sizes })), || Engine.text("")),
				Html.action_button(
					btn_label,
					disabled,
					[Engine.test_id("probe-submit")],
					state.update_by(
						current,
						|s, r| {
							t = r.id.to_str()
							if mode == Profile {
								ids = Str.join_with(r.witnesses.map(|n| n.to_str()), ",")
								ProbeView.send(s, "/api/profile", "{\"target_id\":${t},\"witness_ids\":[${ids}]}")
							} else if r.is_scenario or s.sizes.trim().is_empty() {
								ProbeView.send(s, "/api/bench/runs", "{\"target_id\":${t}}")
							} else {
								match Live.parse_sizes(s.sizes) {
									Ok(values) => ProbeView.send(s, "/api/bench/runs", "{\"target_id\":${t},\"sizes\":[${Live.sizes_text(values)}]}")
									Err(why) => { ..s, message: why }
								}
							}
						},
					),
				),
			],
		)
	}
}

## A failed poll keeps what was known, says so, and asks again. It used to
## empty the panel and stop.
expect {
	good = [("live", [[("enabled", "1"), ("busy", "1")]]), ("probes", [[("probe_id", "7"), ("status", "running")]])]
	failed = ProbeView.answered({ ..ProbeView.blank, data: good }, Err("Could not reach the report server."))
	waited = ProbeView.tick(ProbeView.tick(failed))
	back = ProbeView.answered(waited, Ok(good))
	failed.data == good and failed.wait == 2 and waited.refresh == 1 and waited.data == good and ProbeView.trouble(failed).contains("last answer is shown") and back.failures == 0 and back.problem.is_empty()
}
