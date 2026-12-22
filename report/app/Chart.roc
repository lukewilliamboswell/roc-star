import pf.Engine exposing [Elem, Signal]
import ChartFrame
import Decode
import Fmt
import Stats

## Point charts over report rows. This module turns values into a
## `ChartFrame.Frame`; the frame draws it.
Chart := [].{
	Scale : [Linear, Log10, NormalizedPerX]
	Point : { x : F64, y : F64, label : Str, id : Str, series : U64 }
	Layout : ChartFrame.Frame
	Style : [Dots, Lines, Bars]

	point : Decode.Row, Str, Str, Str, Str, U64 -> List(Chart.Point)
	point = |row, x, y, id, label, series| match (Decode.number(row, x), Decode.number(row, y)) {
		(Ok(a), Ok(b)) => [{ x: a, y: b, id: Decode.text(row, id), label: Decode.text(row, label), series }]
		_ => []
	}

	## The points a scale can show: a logarithm needs positive values, and a
	## cost per unit needs a size.
	scale : Chart.Point, Chart.Scale -> List(Chart.Point)
	scale = |p, style| match style {
		Linear => [p]
		Log10 => if (p.x > 0 and p.y > 0) [p] else []
		NormalizedPerX => if (p.x > 0) [{ ..p, y: p.y / p.x }] else []
	}

	bin : F64, F64, F64, U64 -> U64
	bin = |lo, hi, value, count|
		if count <= 1 {
			0
		} else if hi <= lo {
			count // 2
		} else {
			step = (value - lo).max(0) / (hi - lo) * count.to_f64()
			(step.floor_to_u64_try() ?? 0).min(count - 1)
		}

	color : U64 -> Str
	color = |series| ["var(--c0)", "var(--c2)", "var(--c1)", "var(--warnc)", "var(--bad)", "var(--ok)", "var(--muted)"].get(series % 7) ?? "var(--c0)"

	## Series differ by shape as well as colour.
	symbol : U64 -> ChartFrame.Symbol
	symbol = |series| [Dot, Square, Diamond, Triangle, Ring, Hollow].get(series % 6) ?? Dot

	key : Str, U64 -> ChartFrame.Key
	key = |label, series| { label, symbol: Chart.symbol(series), color: Chart.color(series) }

	## Axis labels name their unit in brackets: `Input size (bytes)`.
	unit_of : Str -> { title : Str, unit : Str }
	unit_of = |label| {
		plain = label.replace_each(" (log scale)", "").replace_each(" (log)", "")
		match plain.split_first(" (") {
			Ok({ before, after }) => if after.ends_with(")") {
				{ title: before, unit: after.drop_suffix(")") }
			} else {
				{ title: plain, unit: "" }
			}
			Err(_) => { title: plain, unit: Chart.implied_unit(plain) }
		}
	}

	## A metric's own label says what it counts.
	implied_unit : Str -> Str
	implied_unit = |title| {
		name = title.with_ascii_lowercased()
		if name.contains(" per ") {
			""
		} else if name.contains("time") {
			"ns"
		} else if name.contains("byte") or name.contains("memory") or name.contains("copied on grow") {
			"bytes"
		} else {
			""
		}
	}

	is_whole : List(F64) -> Bool
	is_whole = |values| values.all(|v| v == (v.round_to_i64_try() ?? 0).to_f64() and v.abs() < 1000000000000)

	layout : Str, Str, Str, Chart.Scale, Chart.Style, List(Chart.Point) -> Chart.Layout
	layout = |uid, x_label, y_label, scale_, style, points| Chart.layout_ext(uid, x_label, y_label, scale_, style, points, "", Err(NoCeiling))

	## `selected_id` is ringed. A ceiling is drawn as a labelled line and
	## always kept in view.
	layout_ext : Str, Str, Str, Chart.Scale, Chart.Style, List(Chart.Point), Str, Try({ y : F64, label : Str }, [NoCeiling]) -> Chart.Layout
	layout_ext = |_, x_label, y_label, scale_, style, points, selected_id, ceiling| {
		ps = points.fold([], |out, p| out.concat(Chart.scale(p, scale_)))
		x_name = Chart.unit_of(x_label)
		y_name = Chart.unit_of(y_label.replace_each(" / byte", "").replace_each(" / unit", ""))
		no_x = if (scale_ == Linear) 0 else points.keep_if(|p| p.x <= 0).len()
		zeros = ChartFrame.zeros({ total: points.len(), x: x_name.title, no_x, y: y_name.title, no_y: points.len() - ps.len() - no_x })
		if ps.is_empty() {
			return ChartFrame.none(if (points.is_empty()) "No measurements for this view." else zeros)
		}
		xs = ps.map(|p| p.x)
		ys = ps.map(|p| p.y)
		limit = match ceiling {
			Ok(c) => if scale_ != Log10 or c.y > 0 {
				[c]
			} else {
				[]
			}
			Err(NoCeiling) => []
		}
		per = if y_label.ends_with(" / byte") {
			" per byte"
		} else if y_label.ends_with(" / unit") {
			" per unit"
		} else {
			""
		}
		x_log = scale_ == Log10 or (scale_ == NormalizedPerX and Stats.max(xs) >= Stats.min(xs) * 20)
		# An amount starts at zero, so a small difference looks small.
		base = if scale_ == Log10 {
			[]
		} else {
			[0]
		}
		bare_x = ChartFrame.axis(x_name.title, x_name.unit, xs)
		bare_y = ChartFrame.axis("${y_name.title}${per}", y_name.unit, ys.concat(limit.map(|c| c.y)).concat(base))
		lines = if style == Lines {
			(0.U64).until(6).fold(
				[],
				|out, series| {
					own = ps.keep_if(|p| p.series == series).map(|p| (p.x, p.y))
					if own.len() < 2 {
						out
					} else {
						out.append(
							Poly(
								own,
								if series == 0 or series == 4 {
									ChartFrame.line(Chart.color(series), 2)
								} else {
									ChartFrame.dashed(Chart.color(series), 2)
								},
							),
						)
					}
				},
			)
		} else {
			[]
		}
		step = Chart.closest(xs)
		marks = ps.map(
			|p| if style == Bars {
				Column({ x: p.x, from: 0, to: p.y, step, color: Chart.color(p.series) })
			} else {
				Sign(p.x, p.y, Chart.symbol(p.series), Chart.color(p.series))
			},
		)
		{
			..ChartFrame.blank,
			about: Chart.about(ps.len(), x_name, xs, "${y_name.title}${per}", y_name.unit, ys),
			aside: zeros,
			x: { ..bare_x, log: x_log, whole: Chart.is_whole(xs) },
			y: { ..bare_y, log: scale_ == Log10, whole: Chart.is_whole(ys) and scale_ != NormalizedPerX },
			marks: lines.concat(limit.map(|c| RuleY(c.y, c.label, "var(--bad)"))).concat(marks),
			hits: ps.map(
				|p| {
					id: p.id,
					label: p.label,
					x: p.x,
					y: p.y,
					reach: if style == Bars {
						Above
					} else {
						Near
					},
				},
			),
			selected: selected_id,
		}
	}

	## The smallest gap between two positions, so bars never overlap.
	closest : List(F64) -> F64
	closest = |xs| {
		sorted = Set.from_list(xs).to_list().sort_with(
			|a, b| if a < b {
				Before
			} else if a > b {
				After
			} else {
				Same
			},
		)
		gaps = sorted.map_with_index(|x, i| (sorted.get(i + 1) ?? (x + 1)) - x)
		if gaps.len() < 2 {
			1
		} else {
			Stats.min(gaps.take_first(gaps.len() - 1))
		}
	}

	about : U64, { title : Str, unit : Str }, List(F64), Str, Str, List(F64) -> Str
	about = |count, x, xs, y_title, y_unit, ys| {
		range = |title, unit, values| "${title} from ${Fmt.unit(Stats.min(values), unit)} to ${Fmt.unit(Stats.max(values), unit)}"
		"${Fmt.plural(count, "point", "points")}. ${range(x.title, x.unit, xs)}; ${range(y_title, y_unit, ys)}."
	}

	view : Str, Str, Signal(ctx, Chart.Layout), (Str -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = ChartFrame.view

	expect Chart.bin(0, 10, 1.99, 5) == 0
	expect Chart.bin(0, 10, 2, 5) == 1
	expect Chart.bin(0, 10, 10, 5) == 4
	expect Chart.unit_of("Input size (bytes)") == { title: "Input size", unit: "bytes" }
	expect Chart.unit_of("Conflicts (log scale)") == { title: "Conflicts", unit: "" }
	expect Chart.unit_of("Wall time") == { title: "Wall time", unit: "ns" }
	expect Chart.closest([1, 4, 2, 9]) == 1
}

## A count axis with a narrow range keeps whole ticks.
expect {
	points = [{ x: 1, y: 17, label: "", id: "a", series: 0 }, { x: 2, y: 18, label: "", id: "b", series: 0 }]
	frame = Chart.layout("t", "Run", "Edges", Linear, Dots, points)
	laid = ChartFrame.lay_axis({ ..frame.y, include: [17, 18] }, 5)
	frame.y.whole and laid.ticks.map(|t| t.label) == ["17", "18"]
}

## Two costs one percent apart stand at almost one height, as the axis starts at
## zero. A chart that starts elsewhere says so.
expect {
	points = [{ x: 36, y: 1019, label: "", id: "a", series: 0 }, { x: 1214, y: 34000, label: "", id: "b", series: 0 }]
	frame = Chart.layout("t", "Stored input size (bytes)", "Wall time / byte", NormalizedPerX, Dots, points)
	laid = ChartFrame.lay_axis(frame.y, 5)
	close = { ..frame, y: { ..frame.y, include: [28, 28.3] } }
	said = |f| ChartFrame.draw(f, "", 600).svg.contains("axis does not start at zero")
	laid.lo == 0 and laid.hi > 28 and !said(frame) and said(close)
}

## A zero is a measurement. A scale without a place for it says so below the
## chart, and says it instead of "no measurements" when nothing is left.
expect {
	at = |scale_, sizes| Chart.layout("t", "Input size (bytes)", "Requested bytes", scale_, Dots, sizes.map(|(x, y)| { x, y, label: "", id: "a", series: 0 }))
	shown = |frame| (frame.hits.len(), frame.aside, if (frame.marks.is_empty()) frame.empty else "")
	shown(at(Log10, [(1, 0), (2, 8), (0, 8)])) == (1, "Input size: 1 of 3 points is zero, which this scale cannot show. Requested bytes: 1 of 3 points is zero, which this scale cannot show.", "")
		and shown(at(Log10, [(1, 0), (2, 0)])) == (0, "", "Requested bytes: all 2 points are zero, which this scale cannot show.")
		and shown(at(Log10, [(0, 0)])) == (0, "", "Input size: the only point is zero, which this scale cannot show.")
		and shown(at(NormalizedPerX, [(1, 0), (0, 5)])) == (1, "Input size: 1 of 2 points is zero, which this scale cannot show.", "")
		and shown(at(Linear, [(1, 0), (0, 5)])) == (2, "", "")
		and shown(at(Log10, [])) == (0, "", "No measurements for this view.")
}
