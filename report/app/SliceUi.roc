import pf.Engine exposing [Elem, Signal]
import pf.Html
import Decode
import Chart
import Fmt
import ReportTable
import Route

SliceUi := [].{
	Plot : { uid : Str, title : Str, x : Str, y : Str, x_label : Str, y_label : Str, id : Str, label : Str, style : Chart.Style, scale : Chart.Scale }
	EvidenceTone : [Neutral, Good, Caution, Problem]
	EvidenceItem : { label : Str, value : Str, tone : SliceUi.EvidenceTone, tooltip : Str }

	item : Str, Str, SliceUi.EvidenceTone -> SliceUi.EvidenceItem
	item = |label, value, tone| { label, value, tone, tooltip: "" }

	item_tip : Str, Str, SliceUi.EvidenceTone, Str -> SliceUi.EvidenceItem
	item_tip = |label, value, tone, tooltip| { label, value, tone, tooltip }

	pick : Signal(ctx, List(Decode.Row)), Str, Str, Str, Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	pick = |items, key, label, name, chosen| SliceUi.pick_with(items, key, label, name, chosen.signal(), chosen)

	pick_with : Signal(ctx, List(Decode.Row)), Str, Str, Str, Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	pick_with = |items, key, label, name, current_id, chosen| {
		choices = items.map(|rs| {
			unique = rs.fold({ seen: Set.empty(), out: [] }, |held, r| {
				id = Decode.text(r, key)
				if held.seen.contains(id) { held } else { { seen: held.seen.insert(id), out: held.out.append((id, Decode.text(r, label))) } }
			})
			unique.out
		})
		value = choices.map2(current_id, |rs, id| {
			rs.find_first(|(k, _)| k == id) ?? (rs.first() ?? ("", ""))
		})
		Html.div("toolbar", [
			Html.span_s(Engine.const(name), [Engine.class("muted")]),
			Html.select(
				Engine.const(name),
				value,
				choices.map(|xs| Engine.Rows.distinct(xs, |(id, _)| id)),
				{ key: |(id, _)| id, label: |(id, text)| if text.is_empty() { id } else { text } },
				[],
				Engine.handle(|event| match event { Chose((id, _)) => [chosen.set(id)], NotOffered => [] }),
			),
		])
	}

	selected : Signal(ctx, List(Decode.Row)), Str, Engine.Cell(st, Str) -> Signal(ctx, Decode.Row)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	selected = |items, key, active| items.map2(active.signal(), |rs, id| rs.find_first(|r| Decode.text(r, key) == id) ?? (rs.first() ?? []))

	selected_rows : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Str, Str -> Signal(ctx, List(Decode.Row))
	selected_rows = |data, active, section, key| data.map2(active, |d, selected_| {
		id = Decode.text(selected_, key)
		Decode.rows(d, section).keep_if(|row| Decode.text(row, key) == id)
	})

	series : List(Decode.Row), Str, Str, Str, List((Str, Str)) -> List(Chart.Point)
	series = |rs, x, id, label, ys| {
		series_points = ys.map_with_index(|(key, title), idx|
			rs.fold([], |out, row| {
				coord = Chart.point(row, x, key, id, label, idx)
				out.concat(coord.map(|p| { ..p, label: "${p.label} · ${title} ${Decode.text(row, key)}" }))
			})
		)
		series_points.fold([], |out, ps| out.concat(ps))
	}

	plot : SliceUi.Plot, Signal(ctx, List(Decode.Row)), (Str -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	plot = |config, items, choose| {
		geometry = items.map(|rs|
			Chart.layout(
				config.uid,
				config.x_label,
				config.y_label,
				config.scale,
				config.style,
				SliceUi.series(rs, config.x, config.id, config.label, [(config.y, config.y_label)]),
			)
		)
		Chart.view(config.uid, config.title, geometry, choose)
	}

	detail : Str, Signal(ctx, Decode.Row), List(ReportTable.Column) -> Elem(ctx)
	detail = |title, row, columns| Html.section(title, "suite-panel", [
		Html.h3(title, ""),
		Engine.element("dl", [Engine.class("suite-details")], columns.map(|c|
			Html.div("", [
				Engine.element("dt", [], [Engine.text(c.label)]),
				Engine.element("dd", [], [Engine.text_s(row.map(|r| {
					value = Decode.text(r, c.key)
					if value.is_empty() { "—" } else { value }
				}))]),
			]),
		)),
	])

	evidence_tone_class : SliceUi.EvidenceTone -> Str
	evidence_tone_class = |tone| match tone {
		Good => "suite-evidence-value ok"
		Caution => "suite-evidence-value warn"
		Problem => "suite-evidence-value bad"
		Neutral => "suite-evidence-value"
	}

	link_chip_text : Decode.RelatedLink -> Str
	link_chip_text = |lnk| {
		prefix = match lnk.link_kind {
			"solve_to_fuzz" => if lnk.direction == "outgoing" { "Fuzz" } else { "Proof" }
			"model_to_fuzz" => if lnk.direction == "outgoing" { "Fuzz" } else { "Model" }
			"mutants_to_spec" => if lnk.direction == "incoming" { "Mutants" } else { "Spec" }
			"symbolic_to_model" => if lnk.direction == "incoming" { "Symbolic" } else { "Model" }
			"fuzz_to_profile" => "Profile"
			"fuzz_to_bench" => "Bench"
			other => other.replace_each("_", " ")
		}
		score = match lnk.peer_mutation_score_pct {
			Ok(pct) => " · ${Fmt.fixed(pct, 0)}%"
			Err(_) => ""
		}
		name = if lnk.peer_name.is_empty() { "#${lnk.peer_target_id.to_str()}" } else { lnk.peer_name }
		"${prefix}: ${name}${score}"
	}

	link_chip_class : Decode.RelatedLink -> Str
	link_chip_class = |lnk| match lnk.peer_mutation_score_pct {
		Ok(pct) => if pct >= 100.0 { "suite-event-chip ok suite-evidence-link" } else { "suite-event-chip warn suite-evidence-link" }
		Err(_) => if ["finding", "error"].contains(lnk.peer_status) {
			"suite-event-chip bad suite-evidence-link"
		} else if ["inconclusive", "passed_bounded"].contains(lnk.peer_status) or ["caveat", "degraded"].contains(lnk.peer_trust_level) {
			"suite-event-chip warn suite-evidence-link"
		} else if ["verified", "improved"].contains(lnk.peer_status) {
			"suite-event-chip ok suite-evidence-link"
		} else {
			"suite-event-chip suite-evidence-link"
		}
	}

	evidence_strip : {
		test_id : Str,
		items : Signal(ctx, List(SliceUi.EvidenceItem)),
		links : Signal(ctx, List(Decode.RelatedLink)),
		token : Signal(ctx, Str),
		empty_links_label : Str,
	} -> Elem(ctx)
	evidence_strip = |props| {
		visible = props.items.map2(props.links, |its, lnks| !its.is_empty() or !lnks.is_empty() or !props.empty_links_label.is_empty())
		Engine.when(
			visible,
			|| Engine.element(
				"section",
				[Engine.class("suite-evidence-strip"), Engine.attr("aria-label", "Evidence and trust boundary"), Engine.test_id(props.test_id)],
				[
					Engine.each(
						props.items.map(|xs| Engine.Rows.distinct(xs, |it| it.label)),
						|entry| Html.div_attrs(
							[
								Engine.class("suite-evidence-item"),
								Engine.attr_presence("title", entry.field(|it| if it.tooltip.is_empty() { Absent } else { Present(it.tooltip) })),
							],
							[
								Html.span_s(entry.field(|it| it.label), [Engine.class("suite-evidence-label")]),
								Html.span_s(entry.field(|it| it.value), [Engine.class_s(entry.field(|it| SliceUi.evidence_tone_class(it.tone)))]),
							],
						),
					),
					Engine.when(
						props.links.map(|lnks| !lnks.is_empty()),
						|| Html.div("suite-evidence-item suite-evidence-links", [
							Html.span_s(Engine.const("Paired"), [Engine.class("suite-evidence-label")]),
							Html.div("suite-chip-row", [
								Engine.each(
									props.links.map(|xs| Engine.Rows.distinct(xs, |lnk| if lnk.link_id.is_empty() { "${lnk.link_kind}:${lnk.peer_target_id.to_str()}" } else { lnk.link_id })),
									|entry| {
										lnk = entry.item()
										href = lnk.map2(props.token.lift_row(), |peer, key| Route.link(Route.target(peer.peer_kind, peer.peer_target_id), key))
										Engine.element("a", [
											Engine.attr_s("href", href),
											Engine.class_s(lnk.map(SliceUi.link_chip_class)),
										], [Engine.text_s(lnk.map(SliceUi.link_chip_text))])
									},
								),
							]),
						]),
						|| Engine.when(
							Engine.const(!props.empty_links_label.is_empty()),
							|| Html.div("suite-evidence-item", [
								Html.span_s(Engine.const("Paired"), [Engine.class("suite-evidence-label")]),
								Html.span_s(Engine.const(props.empty_links_label), [Engine.class("suite-evidence-value muted")]),
							]),
							|| Engine.text(""),
						),
					),
				],
			),
			|| Engine.text(""),
		)
	}
}
