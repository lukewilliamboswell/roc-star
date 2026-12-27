import ChartFrame
import Draw
import Fmt
import Stats

## SVG markup for the bench report's pictures, built as text like `Draw`'s:
## a log-log sparkline, the histogram of a
## case's runs and a function's share of each case. Colours come from CSS
## classes, so the pictures follow the page's light and dark themes.
BenchDraw := [].{

	px : F64 -> Str
	px = |x| Draw.px(x)

	## A log-log line through (size, cost) points, `cls` naming its tone.
	## Both axes share one scale (an exponent of 2.5 fills the height over
	## the size range), so the slope reads as the exponent; faint guides
	## mark n and n² from the first point.
	spark : List({ x : F64, y : F64 }), Str, U64, U64 -> Str
	spark = |points, cls, width, height| {
		pts = points.keep_if(|p| p.x > 0 and p.y > 0)
		if pts.len() < 2 {
			return Draw.svg(width, height, "class=\"spark ${cls}\"", "<line class=\"base\" x1=\"2\" y1=\"${(height // 2).to_str()}\" x2=\"${(width - 2).to_str()}\" y2=\"${(height // 2).to_str()}\"/>")
		}
		lx = pts.map(|p| Stats.ln(p.x))
		ly = pts.map(|p| Stats.ln(p.y))
		x0 = Stats.min(lx)
		x1 = Stats.max(lx)
		y0 = ly.first() ?? 0
		w = width.to_f64() - 6
		h = height.to_f64() - 6
		span = if (x1 > x0) x1 - x0 else 1
		sx = |l| 3 + (l - x0) / span * w
		sy = |l| (3 + h - (l - y0) / (2.5 * span) * h).max(1).min(height.to_f64() - 1)
		guide = |k| "<line class=\"guide\" x1=\"${BenchDraw.px(sx(x0))}\" y1=\"${BenchDraw.px(sy(y0))}\" x2=\"${BenchDraw.px(sx(x1))}\" y2=\"${BenchDraw.px(sy(y0 + k * span))}\"/>"
		coords = List.map2(lx, ly, |a, b| "${BenchDraw.px(sx(a))},${BenchDraw.px(sy(b))}")
		last_x = sx(lx.last() ?? 0)
		last_y = sy(ly.last() ?? 0)
		Draw.svg(width, height, "class=\"spark ${cls}\"", "<title>log-log: the faint lines are n and n²</title>${guide(1)}${guide(2)}<polyline points=\"${Str.join_with(coords, " ")}\"/><circle cx=\"${BenchDraw.px(last_x)}\" cy=\"${BenchDraw.px(last_y)}\" r=\"2.5\"/>")
	}

	Point : { x : F64, y : F64, lo : F64, hi : F64, label : Str }

	Series : { name : Str, ys : List(F64) }

	## `Model` is the host's `fixed + scale * g(n)`, drawn as a curve with
	## its fixed part; `Fitted(k)` a log-log line of slope k.
	Chart : { points : List(BenchDraw.Point), exponent : [NoFit, Fitted(F64), Model({ fixed : F64, scale : F64, shape : Str, power : F64 })], lines : List(BenchDraw.Series), metric : Str }

	## g(n) of a named shape (`power` when it has no name).
	shape_at : Str, F64, F64 -> F64
	shape_at = |shape, power, n|
		if shape == "constant" {
			0
		} else if shape == "log n" {
			Stats.ln(n)
		} else if shape == "linear" {
			n
		} else if shape == "n log n" {
			n * Stats.ln(n)
		} else if shape == "quadratic" {
			n * n
		} else if shape == "cubic" {
			n * n * n
		} else {
			Stats.exp(power * Stats.ln(n))
		}

	## Cost against size on log-log axes: a dot per case at its median with
	## a whisker from its fastest to slowest run, the fitted growth dashed,
	## faint n and n² slopes through the smallest case to read the growth
	## against, and optional per-function cost lines.
	cost : BenchDraw.Chart -> ChartFrame.Frame
	cost = |c| {
		pts = c.points.keep_if(|p| p.x > 0 and p.y > 0)
		name = Fmt.metric_label(c.metric)
		no_x = c.points.keep_if(|p| p.x <= 0).len()
		zeros = ChartFrame.zeros({ total: c.points.len(), x: "Size", no_x, y: name, no_y: c.points.len() - pts.len() - no_x })
		if pts.is_empty() {
			return ChartFrame.none(if (c.points.is_empty()) "No case has a size and a cost in ${name}." else zeros)
		}
		xs = pts.map(|p| p.x)
		joined = c.lines.map(|s| { name: s.name, at: List.map2(c.points.map(|p| p.x), s.ys, |x, y| (x, y)).keep_if(|(x, y)| x > 0 and y > 0) })
		seen = pts.fold([], |out, p| out.concat([p.y, p.lo, p.hi].keep_if(|v| v > 0))).concat(joined.fold([], |out, s| out.concat(s.at.map(|(_, y)| y))))
		(low, high) = (Stats.min(xs), Stats.max(xs))
		top = Stats.max(seen)
		bottom = Stats.min(seen)
		start = pts.first() ?? { x: 1, y: 1, lo: 1, hi: 1, label: "" }
		wide = high > low
		guide = |k, text| {
			reach = high.min(start.x * F64.pow(top / start.y, 1 / k))
			if wide and reach > start.x {
				y = start.y * F64.pow(reach / start.x, k)
				[Poly([(start.x, start.y), (reach, y)], { color: "var(--muted)", width: 1, dash: "1 4" }), Note(reach, y, text, "var(--muted)")]
			} else {
				[]
			}
		}
		within = |curve| curve.keep_if(|(_, y)| y >= bottom * 0.5 and y <= top * 2)
		steps = List.repeat(0.U64, 49).map_with_index(|_, i| low * F64.pow(high / low, i.to_f64() / 48))
		fitted = match c.exponent {
			NoFit => []
			Fitted(k) => {
				n = pts.len().to_f64()
				rise = pts.fold(0, |sum, p| sum + Stats.ln(p.y) - k * Stats.ln(p.x)) / n
				within(steps.map(|x| (x, Stats.exp(rise + k * Stats.ln(x)))))
			}
			Model(f) => within(steps.map(|x| (x, f.fixed + f.scale * BenchDraw.shape_at(f.shape, f.power, x))))
		}
		fit = if wide and fitted.len() > 1 {
			[Poly(fitted, ChartFrame.dashed("var(--ink)", 1.5))]
		} else {
			[]
		}
		fixed = match c.exponent {
			Model(f) if f.fixed >= bottom * 0.5 and f.fixed <= top * 2 => [RuleY(f.fixed, "Fixed part", "var(--warnc)")]
			_ => []
		}
		color = |i| ["var(--c1)", "var(--c2)", "var(--warnc)"].get(i % 3) ?? "var(--c1)"
		symbol = |i| [Square, Diamond, Triangle].get(i % 3) ?? Square
		functions = joined.map_with_index(|s, i| [Poly(s.at, ChartFrame.line(color(i), 1.5))].concat(s.at.map(|(x, y)| Sign(x, y, symbol(i), color(i))))).join()
		whiskers = pts.keep_if(|p| p.lo > 0 and p.hi > p.lo).map(|p| Poly([(p.x, p.lo), (p.x, p.hi)], ChartFrame.line("var(--c0)", 2.5)))
		when_ = |marks, label, sign, tint| if marks.is_empty() {
			[]
		} else {
			[{ label, symbol: sign, color: tint }]
		}
		guides = guide(1, "n").concat(guide(2, "n²"))
		show = |v| Fmt.metric_value(v, c.metric)
		{
			..ChartFrame.blank,
			aside: zeros,
			about: "${name} of ${Fmt.plural(pts.len(), "case", "cases")} against size, on logarithmic scales.",
			height: 280,
			x: { ..ChartFrame.axis("Size", "", xs), log: True, whole: True },
			y: { ..ChartFrame.axis(name, Fmt.field_unit(c.metric), seen), log: True },
			marks: guides.concat(fixed).concat(fit).concat(functions).concat(whiskers).concat(pts.map(|p| Sign(p.x, p.y, Dot, "var(--c0)"))),
			hits: pts.map(|p| { id: "", label: "${p.label}: median ${show(p.y)} (fastest ${show(p.lo)}, slowest ${show(p.hi)})", x: p.x, y: p.y, reach: Near }),
			keys: [{ label: "Median", symbol: Dot, color: "var(--c0)" }]
				.concat(when_(whiskers, "Fastest to slowest run", Line, "var(--c0)"))
				.concat(when_(fit, "Fitted growth", Dashed, "var(--ink)"))
				.concat(when_(guides, "n and n² from the smallest case", Dashed, "var(--muted)"))
				.concat(joined.map_with_index(|s, i| { label: s.name, symbol: symbol(i), color: color(i) })),
		}
	}

	## A histogram of a case's runs from the fastest up to the upper Tukey
	## fence (1.5 IQR above the third quartile), the median marked; runs
	## beyond the fence are piled in a last, shaded bar, so one slow run
	## does not squash the rest into a single bin. With no spread between
	## the quartiles the range ends at the 99th percentile instead.
	histogram : List(F64), F64, F64, U64, U64 -> Str
	histogram = |values, median, mad, width, height| {
		if values.is_empty() {
			return ""
		}
		_ = mad
		sorted = values.sort_with(|a, b| if (a < b) Before else if (a > b) After else Same)
		count = sorted.len()
		lo = sorted.first() ?? 0
		top_v = sorted.last() ?? 0
		q1 = sorted.get(count // 4) ?? lo
		q3 = sorted.get((3 * count) // 4) ?? top_v
		p99 = sorted.get((99 * count) // 100) ?? top_v
		fence = if (q3 > q1) q3 + 1.5 * (q3 - q1) else p99
		hi = fence.min(top_v)
		over = sorted.keep_if(|v| v > hi).len()
		bins = 24
		main_bins = if (over > 0) bins - 2 else bins
		w = width.to_f64()
		h = height.to_f64() - 2
		bin_of = |v| if (hi > lo) (((v - lo) / (hi - lo) * main_bins.to_f64()).floor_to_u64_try() ?? 0).min(main_bins - 1) else main_bins // 2
		counts = sorted.keep_if(|v| v <= hi).fold(List.repeat(0.U64, main_bins), |cs, v| cs.update(bin_of(v), |c| c + 1) ?? cs)
		top = counts.append(over).fold(1, |m, c| if (c > m) c else m).to_f64()
		bw = w / bins.to_f64()
		bar = |cls, i, c| {
			bh = (c.to_f64() / top * h).max(1.5)
			"<rect class=\"${cls}\" x=\"${BenchDraw.px(i.to_f64() * bw + 0.5)}\" y=\"${BenchDraw.px(h - bh + 1)}\" width=\"${BenchDraw.px((bw - 1).max(1))}\" height=\"${BenchDraw.px(bh)}\"/>"
		}
		bars = counts.map_with_index(|c, i| if (c == 0) "" else bar("bin", i, c))
		tail = if (over > 0) "<g><title>${over.to_str()} run${if (over == 1) "" else "s"} beyond the upper fence, up to ${Fmt.compact(top_v)}</title>${bar("bin out", bins - 1, over)}</g>" else ""
		mx = if (hi > lo) (median - lo) / (hi - lo) * (main_bins.to_f64() * bw) else w / 2
		Draw.svg(width, height, "class=\"hist-svg\"", "${Str.join_with(bars, "")}${tail}<line class=\"median\" x1=\"${BenchDraw.px(mx)}\" y1=\"0\" x2=\"${BenchDraw.px(mx)}\" y2=\"${BenchDraw.px(h + 1)}\"/>")
	}

	## A function's share of each case as a strip of bars, smallest size
	## first; the largest case is drawn in the accent.
	shares : List(F64), List(Str), U64, U64 -> Str
	shares = |per_case, labels, width, height| {
		n = per_case.len()
		if n == 0 {
			return ""
		}
		bw = width.to_f64() / n.to_f64()
		h = height.to_f64()
		bars = per_case.map_with_index(
			|s, i| {
				f = if (s.is_finite()) s.max(0).min(1) else 0
				bh = (f * h).max(1)
				cls = if (i + 1 == n) "share last" else "share"
				label = labels.get(i) ?? ""
				"<g><title>${Fmt.xml(label)}: ${Fmt.share(f)}</title><rect class=\"track\" x=\"${BenchDraw.px(i.to_f64() * bw)}\" y=\"0\" width=\"${BenchDraw.px((bw - 2).max(1))}\" height=\"${BenchDraw.px(h)}\"/><rect class=\"${cls}\" x=\"${BenchDraw.px(i.to_f64() * bw)}\" y=\"${BenchDraw.px(h - bh)}\" width=\"${BenchDraw.px((bw - 2).max(1))}\" height=\"${BenchDraw.px(bh)}\"/></g>"
			},
		)
		Draw.svg(width, height, "class=\"share-svg\"", Str.join_with(bars, ""))
	}
}

expect {
	s = BenchDraw.spark([{ x: 1, y: 1 }, { x: 10, y: 100 }], "bad", 100, 20)
	s.contains("polyline") and s.contains("spark bad")
}

expect {
	h = BenchDraw.histogram([1, 1, 1, 1, 2, 2, 2, 10], 1.5, 0.5, 48, 20)
	h.contains("bin out") and h.contains("median")
}

expect BenchDraw.histogram([], 0, 0, 48, 20) == ""

expect {
	c = BenchDraw.cost({ points: [{ x: 64, y: 100, lo: 90, hi: 120, label: "a" }, { x: 256, y: 1600, lo: 1500, hi: 1700, label: "b" }], exponent: Fitted(2), lines: [{ name: "scan", ys: [50, 800] }], metric: "instructions" })
	c.keys.map(|k| k.label) == ["Median", "Fastest to slowest run", "Fitted growth", "n and n² from the smallest case", "scan"] and c.hits.first().map_ok(|h| h.label.starts_with("a: median 100")) == Ok(True)
}

expect BenchDraw.cost({ points: [], exponent: NoFit, lines: [], metric: "instructions" }).empty.starts_with("No case")

## A size that allocated nothing was measured, and has no place on a log scale.
expect {
	at = |costs| BenchDraw.cost({ points: costs.map_with_index(|y, i| { x: 64 * (i + 1).to_f64(), y, lo: y, hi: y, label: "" }), exponent: NoFit, lines: [{ name: "scan", ys: costs }], metric: "allocs" })
	some = at([0, 4, 8])
	some.aside == "Allocation calls: 1 of 3 points is zero, which this scale cannot show."
		and some.marks.any(|m| m == Poly([(128, 4), (192, 8)], ChartFrame.line("var(--c1)", 1.5)))
		and at([0, 0]).empty == "Allocation calls: all 2 points are zero, which this scale cannot show." and at([4, 8]).aside.is_empty()
}

expect BenchDraw.shares([0.5, 1], ["a", "b"], 20, 10).contains("share last")

## The host's model is a curve with its fixed part marked.
expect {
	c = BenchDraw.cost({ points: [{ x: 64, y: 164, lo: 160, hi: 170, label: "a" }, { x: 256, y: 356, lo: 350, hi: 360, label: "b" }], exponent: Model({ fixed: 100, scale: 1, shape: "linear", power: 1 }), lines: [], metric: "instructions" })
	c.marks.any(|m| m == RuleY(100, "Fixed part", "var(--warnc)")) and c.keys.any(|k| k.label == "Fitted growth")
}

expect BenchDraw.shape_at("quadratic", 0, 3) == 9 and BenchDraw.shape_at("linear", 0, 3) == 3
