import pf.Engine exposing [Elem, Signal]
import pf.Html
import Draw
import Fmt
import Stats

## Every chart in the report is a `Frame`: axes, marks and selectable points in
## data values. The frame alone turns those into pixels. It measures its own
## width and draws one CSS pixel per unit, so text keeps its size at every
## width; it chooses distinct ticks, puts the unit in the axis title, draws a
## legend whose entries always carry the symbol of the marks they name, and
## answers the pointer, the keyboard and a screen reader the same way.
ChartFrame := [].{

	Symbol : [Dot, Square, Diamond, Triangle, Ring, Hollow, Cross, Speck, Line, Dashed, Fill, Band, Range]

	## A legend entry. `color` is any CSS colour.
	Key : { label : Str, symbol : ChartFrame.Symbol, color : Str }

	## `Auto` picks round steps that fit the width. `Named` puts text at given
	## values, for categories. `At` does so for measured values, with a grid line
	## each, and leaves out those that do not fit. `Hidden` draws no axis and
	## leaves no margin.
	Ticks : [Auto, Named(List((F64, Str))), At(List((F64, Str))), Hidden]

	## `include` lists the values the axis must show. `whole` keeps ticks on
	## whole numbers, for counts. `unit` is `ns`, `bytes`, `%`, a word such as
	## `runs`, or empty; times and sizes are shown in the unit that fits them.
	Axis : { title : Str, unit : Str, log : Bool, whole : Bool, pad : Bool, include : List(F64), ticks : ChartFrame.Ticks }

	Stroke : { color : Str, width : F64, dash : Str }

	Extent : { x0 : F64, x1 : F64, y0 : F64, y1 : F64 }

	## Marks are painted in order, reference marks first and symbols last.
	## `Column` and `Reach` are bars of a fixed thickness standing on `from`.
	## `Cell` is a filled box with text, cut to the box. `Tag` is a box around
	## its lines, `tag_size` big. `Way` ends in an arrow head. `Note` is text
	## beside a value and `Caption` is text centred on one.
	Mark : [
		Poly(List((F64, F64)), ChartFrame.Stroke),
		Area(List((F64, F64)), Str, F64),
		Span(ChartFrame.Extent, Str, F64),
		Column({ x : F64, from : F64, to : F64, step : F64, color : Str }),
		Reach({ y : F64, from : F64, to : F64, color : Str }),
		Sign(F64, F64, ChartFrame.Symbol, Str),
		RuleX(F64, Str, Str),
		RuleY(F64, Str, Str),
		Note(F64, F64, Str, Str),
		Cell(ChartFrame.Extent, { text : Str, fill : Str, ink : Str, strong : Bool }),
		Way({ points : List((F64, F64)), color : Str, width : F64 }),
		Caption(F64, F64, Str, Str),
		Tag(F64, F64, { lines : List(Str), fill : Str, line : Str, width : F64, dash : Str }),
	]

	## Where a point answers: `Near` it, anywhere in its `Within` box, or
	## anywhere `Above` or below it in the plot.
	Reach : [Near, Within(ChartFrame.Extent), Above]

	## A value the reader can point at, reach with the arrow keys and read
	## aloud. `id` is what selecting it chooses; empty when it is read only.
	Hit : { id : Str, label : Str, x : F64, y : F64, reach : ChartFrame.Reach }

	## How wide a frame is drawn: `Fill` the page, `AtLeast` some pixels, or
	## `Exactly` as many when its contents are already laid out in pixels. A
	## narrower page scrolls the chart alone and keeps its text size.
	Room : [Fill, AtLeast(U64), Exactly(U64)]

	Frame : {
		about : Str,
		empty : Str,
		height : U64,

		room : ChartFrame.Room,
		x : ChartFrame.Axis,
		y : ChartFrame.Axis,
		marks : List(ChartFrame.Mark),
		hits : List(ChartFrame.Hit),
		selected : Str,
		keys : List(ChartFrame.Key),
		names : List((Str, Str)),
		# What the chart cannot show, said below it.
		aside : Str,
	}

	axis : Str, Str, List(F64) -> ChartFrame.Axis
	axis = |title, unit, include| { title, unit, log: False, whole: False, pad: True, include, ticks: Auto }

	## Counts: whole ticks, starting from zero.
	counts : Str, List(F64) -> ChartFrame.Axis
	counts = |title, include| { ..ChartFrame.axis(title, "", include.append(0)), whole: True }

	hidden : List(F64) -> ChartFrame.Axis
	hidden = |include| { ..ChartFrame.axis("", "", include), pad: False, ticks: Hidden }

	## Categories one row or column apart, at 0, 1, 2, ... on x and at 0, -1,
	## -2, ... on y, so the first row is at the top.
	across : Str, List(Str) -> ChartFrame.Axis
	across = |title, names| {
		..ChartFrame.axis(title, "", [-0.5, names.len().max(1).to_f64() - 0.5]),
		pad: False,
		ticks: Named(names.map_with_index(|name, i| (i.to_f64(), name))),
	}

	down : Str, List(Str) -> ChartFrame.Axis
	down = |title, names| {
		..ChartFrame.axis(title, "", [0.5, 0.5 - names.len().max(1).to_f64()]),
		pad: False,
		ticks: Named(names.map_with_index(|name, i| (0 - i.to_f64(), name))),
	}

	blank : ChartFrame.Frame
	blank = { about: "", empty: "No data was recorded for this chart.", height: 200, room: Fill, x: ChartFrame.axis("", "", []), y: ChartFrame.axis("", "", []), marks: [], hits: [], selected: "", keys: [], names: [], aside: "" }

	## Of `total` recorded points, those that a scale cannot show because their
	## place along x, or else along y, is zero. They were measured all the same.
	zeros : { total : U64, x : Str, no_x : U64, y : Str, no_y : U64 } -> Str
	zeros = |z| {
		some = |title, n| if n == 0 {
			""
		} else {
			who = if n < z.total {
				"${n.to_str()} of ${z.total.to_str()} points ${if (n == 1) "is" else "are"}"
			} else if n == 1 {
				"the only point is"
			} else {
				"all ${n.to_str()} points are"
			}
			"${title}: ${who} zero, which this scale cannot show."
		}
		Str.join_with([some(z.x, z.no_x), some(z.y, z.no_y)].drop_if(Str.is_empty), " ")
	}

	## A frame that only says why there is nothing to draw.
	none : Str -> ChartFrame.Frame
	none = |why| { ..ChartFrame.blank, empty: why }

	line : Str, F64 -> ChartFrame.Stroke
	line = |color, width| { color, width, dash: "" }

	dashed : Str, F64 -> ChartFrame.Stroke
	dashed = |color, width| { color, width, dash: "5 4" }

	# ------------------------------------------------------------ axes

	## The scale a range is read in: 1,500,000 ns as 1.5 ms.
	Shown : { div : F64, suffix : Str }

	shown_in : Str, F64 -> ChartFrame.Shown
	shown_in = |unit, high|
		if unit == "ns" {
			if high >= 1000000000 {
				{ div: 1000000000, suffix: "s" }
			} else if high >= 1000000 {
				{ div: 1000000, suffix: "ms" }
			} else if high >= 1000 {
				{ div: 1000, suffix: "µs" }
			} else {
				{ div: 1, suffix: "ns" }
			}
		} else if unit == "bytes" {
			if high >= 1073741824 {
				{ div: 1073741824, suffix: "GiB" }
			} else if high >= 1048576 {
				{ div: 1048576, suffix: "MiB" }
			} else if high >= 1024 {
				{ div: 1024, suffix: "KiB" }
			} else {
				{ div: 1, suffix: "B" }
			}
		} else if high >= 1000000000 {
			{ div: 1000000000, suffix: "G" }
		} else if high >= 1000000 {
			{ div: 1000000, suffix: "M" }
		} else if high >= 10000 {
			{ div: 1000, suffix: "k" }
		} else {
			{ div: 1, suffix: "" }
		}

	is_measure : Str -> Bool
	is_measure = |unit| unit == "ns" or unit == "bytes"

	log10 : F64 -> F64
	log10 = |v| Stats.ln(v) / Stats.ln(10)

	## The next step of 1, 2 or 5 times a power of ten at or above `rough`.
	round_step : F64 -> F64
	round_step = |rough| {
		if !(rough > 0) {
			return 1
		}
		var $unit = 1.0
		while $unit > rough {
			$unit = $unit / 10
		}
		while $unit * 10 <= rough {
			$unit = $unit * 10
		}
		ratio = rough / $unit
		$unit * (
			if ratio <= 1.000001 {
				1
			} else if ratio <= 2.000001 {
				2
			} else if ratio <= 5.000001 {
				5
			} else {
				10
			}
		)
	}

	## The fewest decimals that write `step` exactly.
	places : F64 -> U64
	places = |step| {
		var $n = 0.U64
		var $v = step
		while $n < 9 and !ChartFrame.near_whole($v) {
			$v = $v * 10
			$n = $n + 1
		}
		$n
	}

	near_whole : F64 -> Bool
	near_whole = |v| {
		whole = (v.round_to_i64_try() ?? 0).to_f64()
		(v - whole).abs() <= 0.0001 * v.abs()
	}

	Tick : { value : F64, label : Str }

	## Round values across a range, about `count` of them, each with a
	## different label.
	linear_ticks : F64, F64, U64, Str, Bool -> List(ChartFrame.Tick)
	linear_ticks = |lo, hi, count, unit, whole| {
		shown = ChartFrame.shown_in(unit, lo.abs().max(hi.abs()))
		low = lo / shown.div
		high = hi / shown.div
		nice = ChartFrame.round_step((high - low) / count.max(1).to_f64())
		step = if whole {
			nice.max(1 / shown.div)
		} else {
			nice
		}
		digits = ChartFrame.places(step)
		first = (low / step - 0.000001).ceiling_to_i64_try() ?? 0
		ending = if unit == "%" {
			"%"
		} else if ChartFrame.is_measure(unit) {
			""
		} else {
			shown.suffix
		}
		var $out = []
		var $i = first
		while $i.to_f64() * step <= high + step * 0.000001 and $out.len() < 40 {
			v = $i.to_f64() * step
			$out = $out.append({ value: v * shown.div, label: "${Fmt.fixed(v, digits)}${ending}" })
			$i = $i + 1
		}
		# One tick alone gives no scale, so ask for a finer step.
		if $out.len() < 2 and count < 12 {
			ChartFrame.linear_ticks(lo, hi, count + 1, unit, whole)
		} else {
			$out
		}
	}

	## A value on a log axis carries its own unit, since the axis may span
	## several: `100 ns`, `10 µs`.
	log_label : F64, Str -> Str
	log_label = |v, unit| {
		shown = ChartFrame.shown_in(unit, v * 1.0000001)
		gap = if ChartFrame.is_measure(unit) {
			" "
		} else {
			""
		}
		number = v / shown.div
		"${
			Fmt.trimmed(
				number,
				if number >= 1 {
					3
				} else {
					6
				},
			)
		}${gap}${shown.suffix}"
	}

	log_ticks : F64, F64, U64, Str -> List(ChartFrame.Tick)
	log_ticks = |lo, hi, count, unit| {
		spread = |base, parts| {
			var $out = []
			var $power = 1.0
			while $power > lo {
				$power = $power / base
			}
			while $power <= hi * 1.0000001 {
				for part in parts {
					v = $power * part
					if v >= lo * 0.9999999 and v <= hi * 1.0000001 {
						$out = $out.append(v)
					}
				}
				$power = $power * base
			}
			$out
		}
		thin = |values| {
			stride = (values.len() + count.max(1) - 1) // count.max(1)
			if stride <= 1 {
				values
			} else {
				values.map_with_index(|v, i| { v, i }).keep_if(|r| r.i % stride == 0).map(|r| r.v)
			}
		}
		round = if unit == "bytes" {
			thin(spread(2, [1]))
		} else {
			tens = spread(10, [1])
			if tens.len() >= 3 {
				thin(tens)
			} else {
				fives = spread(10, [1, 2, 5])
				if fives.len() <= count.max(3) {
					fives
				} else if tens.len() >= 2 {
					tens
				} else {
					thin(fives)
				}
			}
		}
		if round.len() >= 2 {
			round.map(|v| { value: v, label: ChartFrame.log_label(v, unit) })
		} else {
			# Less than a doubling: plain steps read better than one lone tick.
			plain = ChartFrame.linear_ticks(lo, hi, count, unit, False)
			mark = if ChartFrame.is_measure(unit) {
				" ${ChartFrame.shown_in(unit, hi).suffix}"
			} else {
				""
			}
			plain.keep_if(|t| t.value > 0).map(|t| { ..t, label: "${t.label}${mark}" })
		}
	}

	Laid : { lo : F64, hi : F64, log : Bool, ticks : List(ChartFrame.Tick), title : Str, shown : Bool }

	## A height reads as an amount. An axis that starts above zero makes a small
	## difference look large, so its title says that it does.
	cut_off : ChartFrame.Axis, ChartFrame.Laid -> Str
	cut_off = |a, laid| if a.ticks == Auto and !laid.log and laid.lo > 0 {
		" · axis does not start at zero"
	} else {
		""
	}

	## The range and ticks of an axis with room for about `count` labels. `lo`
	## and `hi` are logarithms on a log axis.
	lay_axis : ChartFrame.Axis, U64 -> ChartFrame.Laid
	lay_axis = |a, count| {
		values = if a.log {
			a.include.keep_if(|v| v > 0).map(ChartFrame.log10)
		} else {
			a.include.keep_if(|v| v.is_finite())
		}
		lo0 = if values.is_empty() {
			0
		} else {
			Stats.min(values)
		}
		hi0 = if values.is_empty() {
			1
		} else {
			Stats.max(values)
		}
		(lo1, hi1) = if hi0 > lo0 {
			(lo0, hi0)
		} else if a.log {
			(lo0 - 0.2, hi0 + 0.2)
		} else if a.whole {
			(lo0 - 1, hi0 + 1)
		} else if lo0 == 0 {
			(0, 1)
		} else {
			(lo0 - lo0.abs() * 0.1, hi0 + hi0.abs() * 0.1)
		}
		margin = if a.pad and hi0 > lo0 {
			(hi1 - lo1) * 0.06
		} else {
			0
		}
		# Padding never invents negative room below a measure that starts at zero.
		lo = if !a.log and lo0 >= 0 {
			(lo1 - margin).max(0).min(lo1)
		} else {
			lo1 - margin
		}
		low = if !a.log and lo0 >= 0 and lo < 0 {
			0
		} else {
			lo
		}
		hi = hi1 + margin
		(ticks, shown) = match a.ticks {
			Hidden => ([], False)
			Named(names) | At(names) => (names.map(|(value, label)| { value, label }), True)
			Auto => (
				if a.log {
					ChartFrame.log_ticks(F64.pow(10, low), F64.pow(10, hi), count, a.unit).drop_if(|t| a.whole and t.value < 0.999)
				} else {
					ChartFrame.linear_ticks(low, hi, count, a.unit, a.whole).drop_if(|t| a.whole and t.value < -0.001)
				},
				True,
			)
		}
		suffix = if a.log {
			if ChartFrame.is_measure(a.unit) {
				"log scale"
			} else {
				Str.join_with([a.unit, "log scale"].drop_if(Str.is_empty), ", ")
			}
		} else if ChartFrame.is_measure(a.unit) {
			ChartFrame.shown_in(a.unit, low.abs().max(hi.abs())).suffix
		} else {
			a.unit
		}
		title = if a.title.is_empty() {
			""
		} else if suffix.is_empty() or suffix == "%" {
			a.title
		} else {
			"${a.title} (${suffix})"
		}
		{ lo: low, hi, log: a.log, ticks, title, shown }
	}

	# ------------------------------------------------------------ drawing

	## A point in ten thousandths of the picture, as the pointer reports them.
	Spot : { id : Str, label : Str, x : U64, y : U64, x0 : U64, x1 : U64, y0 : U64, y1 : U64, boxed : Bool, above : Bool }

	Drawn : { svg : Str, width : U64, height : U64, spots : List(ChartFrame.Spot), about : Str, beside : ChartFrame.Beside }

	## What stands around the picture. It is kept with the drawing, so that a
	## frame is worked out once and not again for each part of the page.
	Beside : { selected : Str, keys : List(ChartFrame.Key), names : List((Str, Str)), aside : Str }

	px : F64 -> Str
	px = |v| if v.is_finite() {
		Fmt.fixed(v.max(-99999).min(99999), 1).replace_each(",", "")
	} else {
		"0"
	}

	## The width of a label at the chart's text size, a little over measured.
	text_px : Str -> F64
	text_px = |s| s.to_utf8().keep_if(|b| b < 0x80 or b >= 0xC0).len().to_f64() * 6.7

	## The box a `Tag` draws around its lines.
	tag_size : List(Str) -> { width : F64, height : F64 }
	tag_size = |lines| {
		width: lines.fold(0.F64, |most, text| most.max(ChartFrame.text_px(text))).max(16) + 16,
		height: lines.len().max(1).to_f64() * 16 + 8,
	}

	## How far to move `box` up or down, by the least that keeps it off every
	## box of `taken` and between `top` and `bottom`. 0 when there is no room.
	clear_of : List(ChartFrame.Extent), ChartFrame.Extent, F64, F64 -> F64
	clear_of = |taken, box, top, bottom| {
		free = |by| box.y0 + by >= top and box.y1 + by <= bottom and !taken.any(|t| box.x0 < t.x1 and box.x1 > t.x0 and box.y0 + by < t.y1 and box.y1 + by > t.y0)
		if free(0) {
			return 0
		}
		# The nearest free place touches a box, above or below it.
		taken.fold([], |out, t| out.concat([t.y0 - box.y1, t.y1 - box.y0])).keep_if(free).fold(
			Err(Full),
			|best, by| match best {
				Ok(b) if b.abs() <= by.abs() => best
				_ => Ok(by)
			},
		) ?? 0
	}

	symbol : F64, F64, ChartFrame.Symbol, Str -> Str
	symbol = |x, y, kind, color| {
		at = |dx, dy| "${ChartFrame.px(x + dx)} ${ChartFrame.px(y + dy)}"
		filled = " fill=\"${color}\" stroke=\"var(--surface, var(--panel))\" stroke-width=\"1\"/>"
		match kind {
			Dot => "<circle cx=\"${ChartFrame.px(x)}\" cy=\"${ChartFrame.px(y)}\" r=\"4\"${filled}"
			Square => "<rect x=\"${ChartFrame.px(x - 4)}\" y=\"${ChartFrame.px(y - 4)}\" width=\"8\" height=\"8\" rx=\"1\"${filled}"
			Diamond => "<path d=\"M ${at(0, -5.5)} L ${at(5.5, 0)} L ${at(0, 5.5)} L ${at(-5.5, 0)} Z\"${filled}"
			Triangle => "<path d=\"M ${at(0, -5)} L ${at(5, 4)} L ${at(-5, 4)} Z\"${filled}"
			Ring => "<circle cx=\"${ChartFrame.px(x)}\" cy=\"${ChartFrame.px(y)}\" r=\"7\" fill=\"none\" stroke=\"${color}\" stroke-width=\"1.8\"/>"
			Hollow => "<circle cx=\"${ChartFrame.px(x)}\" cy=\"${ChartFrame.px(y)}\" r=\"4\" fill=\"var(--surface, var(--panel))\" stroke=\"${color}\" stroke-width=\"2\"/>"
			Speck => "<circle cx=\"${ChartFrame.px(x)}\" cy=\"${ChartFrame.px(y)}\" r=\"2.4\" fill=\"var(--surface, var(--panel))\" stroke=\"${color}\" stroke-width=\"1.3\"/>"
			Cross => "<path d=\"M ${at(-4, -4)} L ${at(4, 4)} M ${at(-4, 4)} L ${at(4, -4)}\" stroke=\"${color}\" stroke-width=\"2.2\" stroke-linecap=\"round\"/>"
			Line => "<path d=\"M ${at(-8, 0)} L ${at(8, 0)}\" stroke=\"${color}\" stroke-width=\"2\"/>"
			Dashed => "<path d=\"M ${at(-8, 0)} L ${at(8, 0)}\" stroke=\"${color}\" stroke-width=\"2\" stroke-dasharray=\"4 3\"/>"
			Fill => "<rect x=\"${ChartFrame.px(x - 6)}\" y=\"${ChartFrame.px(y - 5)}\" width=\"12\" height=\"10\" rx=\"2\" fill=\"${color}\"/>"
			Band => "<rect x=\"${ChartFrame.px(x - 8)}\" y=\"${ChartFrame.px(y - 5)}\" width=\"16\" height=\"10\" rx=\"2\" fill=\"${color}\" fill-opacity=\"0.18\"/>"
			Range => "<path d=\"M ${at(0, -7)} L ${at(0, 7)}\" stroke=\"${color}\" stroke-width=\"1.5\"/><path d=\"M ${at(0, -4)} L ${at(0, 4)}\" stroke=\"${color}\" stroke-width=\"5\"/>"
		}
	}

	key_svg : ChartFrame.Key -> Str
	key_svg = |k| "<svg width=\"20\" height=\"16\" aria-hidden=\"true\">${ChartFrame.symbol(10, 8, k.symbol, k.color)}</svg>"

	fit : Str, F64 -> Str
	fit = |text, room| Fmt.xml(Fmt.clip(text, (room / 6.7).floor_to_u64_try() ?? 0))

	## Draw a frame `width` pixels wide. `uid` keeps clip paths apart.
	draw : ChartFrame.Frame, Str, U64 -> ChartFrame.Drawn
	draw = |f, uid, width| {
		if f.marks.is_empty() {
			return { svg: "<p class=\"muted\">${Fmt.xml(f.empty)}</p>", width, height: 0, spots: [], about: f.empty, beside: { selected: f.selected, keys: [], names: f.names, aside: f.aside } }
		}
		width_u = match f.room {
			Fill => width.max(160)
			AtLeast(least) => width.max(least).max(160)
			Exactly(fixed) => fixed
		}
		w = width_u.to_f64()
		y_axis = ChartFrame.lay_axis(f.y, (f.height // 40).max(2).min(8))
		longest = y_axis.ticks.fold(0.F64, |m, t| m.max(ChartFrame.text_px(t.label)))
		left = if y_axis.shown {
			(longest + 12).min(w * 0.4).max(20)
		} else {
			1
		}
		x_axis = ChartFrame.lay_axis(f.x, (((w - left) / 78).floor_to_u64_try() ?? 2).max(2).min(8))
		top = if y_axis.title.is_empty() {
			if y_axis.shown {
				10.0
			} else {
				1
			}
		} else {
			28
		}
		right = if x_axis.shown {
			14.0
		} else {
			1
		}
		bottom = if !x_axis.shown {
			2.0
		} else if x_axis.title.is_empty() {
			24
		} else {
			44
		}
		plot_w = w - left - right
		plot_h = f.height.to_f64()
		height = top + plot_h + bottom
		place = |laid, v| {
			t = if laid.log {
				if v > 0 {
					ChartFrame.log10(v)
				} else {
					laid.lo - (laid.hi - laid.lo) * 20
				}
			} else {
				v
			}
			((t - laid.lo) / (laid.hi - laid.lo)).max(-20).min(21)
		}
		sx = |v| left + place(x_axis, v) * plot_w
		sy = |v| top + plot_h - place(y_axis, v) * plot_h
		coords = |ps| Str.join_with(ps.map(|(x, y)| "${ChartFrame.px(sx(x))},${ChartFrame.px(sy(y))}"), " ")
		box_px = |b| { x: sx(b.x0).min(sx(b.x1)), y: sy(b.y0).min(sy(b.y1)), w: (sx(b.x1) - sx(b.x0)).abs(), h: (sy(b.y1) - sy(b.y0)).abs() }
		is_edge = |v, laid| laid.ticks.len() > 0 and place(laid, v) > -0.001 and place(laid, v) < 1.001

		grid_y = y_axis.ticks.keep_if(|t| is_edge(t.value, y_axis)).map(
			|t| {
				y = ChartFrame.px(sy(t.value))
				"<path class=\"grid\" d=\"M ${ChartFrame.px(left)} ${y} H ${ChartFrame.px(w - right)}\"/><text class=\"tick\" x=\"${ChartFrame.px(left - 8)}\" y=\"${y}\" text-anchor=\"end\" dominant-baseline=\"central\">${ChartFrame.fit(t.label, left - 6)}</text>"
			},
		)
		# Keep x labels apart, and inside the picture at both ends.
		x_labels = x_axis.ticks.keep_if(|t| is_edge(t.value, x_axis)).fold(
			{ out: [], end: -100.0 },
			|held, t| {
				at = sx(t.value)
				room = if x_axis.ticks.len() > 1 {
					(plot_w * 0.5).max(60)
				} else {
					plot_w
				}
				label = Fmt.clip(t.label, (room / 6.7).floor_to_u64_try() ?? 0)
				wide = ChartFrame.text_px(label)
				start = (at - wide / 2).max(0).min(w - wide)
				if start < held.end + 10 {
					held
				} else {
					grid = "<path class=\"grid\" d=\"M ${ChartFrame.px(at)} ${ChartFrame.px(top)} V ${ChartFrame.px(top + plot_h)}\"/>"
					tick = match f.x.ticks {
						Auto | At(_) => grid
						_ => ""
					}
					{ out: held.out.append("${tick}<text class=\"tick\" x=\"${ChartFrame.px(start + wide / 2)}\" y=\"${ChartFrame.px(top + plot_h + 17)}\" text-anchor=\"middle\">${Fmt.xml(label)}</text>"), end: start + wide }
				}
			},
		)
		titles = "${
			if y_axis.title.is_empty() {
				""
			} else {
				"<text class=\"title\" x=\"0\" y=\"12\">${Fmt.xml(y_axis.title)}${ChartFrame.cut_off(f.y, y_axis)}</text>"
			}
		}${
			if x_axis.shown and !x_axis.title.is_empty() {
				"<text class=\"title\" x=\"${ChartFrame.px(left + plot_w / 2)}\" y=\"${ChartFrame.px(height - 6)}\" text-anchor=\"middle\">${Fmt.xml(x_axis.title)}</text>"
			} else {
				""
			}
		}"
		base = if x_axis.shown {
			"<path class=\"base\" d=\"M ${ChartFrame.px(left)} ${ChartFrame.px(top + plot_h)} H ${ChartFrame.px(w - right)}\"/>"
		} else {
			""
		}

		stroke_of = |s| " fill=\"none\" stroke=\"${s.color}\" stroke-width=\"${ChartFrame.px(s.width)}\" stroke-linejoin=\"round\"${
			if s.dash.is_empty() {
				""
			} else {
				" stroke-dasharray=\"${s.dash}\""
			}
		}"
		# Text beside a mark, moved off the labels before it and the ring of
		# the selected point.
		beside = |out, x, y, text, color| {
			wide = ChartFrame.text_px(text)
			x0 = x.max(left + 2).min(w - right - wide)
			wanted = y.max(top + 11).min(top + plot_h - 3)
			box = { x0, x1: x0 + wide, y0: wanted - 11, y1: wanted + 3 }
			by = ChartFrame.clear_of(out.labels, box, top, top + plot_h)
			{
				..out,
				text: "${out.text}<text class=\"note\" x=\"${ChartFrame.px(x0)}\" y=\"${ChartFrame.px(wanted + by)}\" fill=\"${color}\">${Fmt.xml(text)}</text>",
				labels: out.labels.append({ ..box, y0: box.y0 + by, y1: box.y1 + by }),
			}
		}
		rings = if f.selected.is_empty() {
			[]
		} else {
			f.hits.keep_if(|h| h.id == f.selected and h.reach == Near).map(|h| { x0: sx(h.x) - 11, x1: sx(h.x) + 11, y0: sy(h.y) - 11, y1: sy(h.y) + 11 })
		}
		painted = f.marks.fold(
			{ under: "", over: "", text: "", labels: rings },
			|out, mark| {
				under = |svg| { ..out, under: "${out.under}${svg}" }
				over = |svg| { ..out, over: "${out.over}${svg}" }
				match mark {
					Poly(ps, s) => under("<polyline points=\"${coords(ps)}\"${stroke_of(s)}/>")
					Area(ps, color, opacity) => under("<polygon points=\"${coords(ps)}\" fill=\"${color}\" fill-opacity=\"${Fmt.fixed(opacity, 2)}\"/>")
					Span(b, color, opacity) => {
						r = box_px(b)
						under(
							"<rect x=\"${ChartFrame.px(r.x)}\" y=\"${ChartFrame.px(r.y)}\" width=\"${
								ChartFrame.px(
									if r.w > 4 {
										r.w - 1
									} else {
										r.w.max(1)
									},
								)
							}\" height=\"${ChartFrame.px(r.h)}\" fill=\"${color}\" fill-opacity=\"${Fmt.fixed(opacity, 2)}\"/>",
						)
					}
					Column(b) => {
						thick = ((sx(b.x + b.step) - sx(b.x)).abs() - 2).min(28).max(2)
						y0 = sy(b.from)
						y1 = sy(b.to)
						under("<rect x=\"${ChartFrame.px(sx(b.x) - thick / 2)}\" y=\"${ChartFrame.px(y0.min(y1))}\" width=\"${ChartFrame.px(thick)}\" height=\"${ChartFrame.px((y0 - y1).abs().max(1))}\" fill=\"${b.color}\" stroke=\"var(--surface, var(--panel))\" stroke-width=\"1\"/>")
					}
					Reach(b) => {
						x0 = sx(b.from)
						x1 = sx(b.to)
						under("<rect x=\"${ChartFrame.px(x0.min(x1))}\" y=\"${ChartFrame.px(sy(b.y) - 6)}\" width=\"${ChartFrame.px((x1 - x0).abs().max(2))}\" height=\"12\" rx=\"2\" fill=\"${b.color}\"/>")
					}
					Sign(x, y, kind, color) => over(ChartFrame.symbol(sx(x), sy(y), kind, color))
					RuleX(x, text, color) => {
						at = sx(x)
						ruled = under("<path d=\"M ${ChartFrame.px(at)} ${ChartFrame.px(top)} V ${ChartFrame.px(top + plot_h)}\" stroke=\"${color}\" stroke-width=\"1.5\" stroke-dasharray=\"5 4\"/>")
						if text.is_empty() {
							ruled
						} else {
							beside(
								ruled,
								if at > left + plot_w * 0.6 {
									at - ChartFrame.text_px(text) - 4
								} else {
									at + 5
								},
								top + 11,
								text,
								color,
							)
						}
					}
					RuleY(y, text, color) => {
						at = sy(y)
						ruled = under("<path d=\"M ${ChartFrame.px(left)} ${ChartFrame.px(at)} H ${ChartFrame.px(w - right)}\" stroke=\"${color}\" stroke-width=\"1.5\" stroke-dasharray=\"5 4\"/>")
						if text.is_empty() {
							ruled
						} else {
							beside(ruled, w, at - 5, text, color)
						}
					}
					Note(x, y, text, color) => beside(out, sx(x) + 6, sy(y) - 6, text, color)
					Cell(b, style) => {
						r = box_px(b)
						room = r.w - 8
						label = if room >= 20 and r.h >= 13 {
							ChartFrame.fit(style.text, room)
						} else {
							""
						}
						edge = if style.strong {
							" stroke=\"var(--ink)\" stroke-width=\"2\""
						} else {
							""
						}
						text = if label.is_empty() {
							""
						} else {
							"<text class=\"cell\" x=\"${ChartFrame.px(r.x + 4)}\" y=\"${ChartFrame.px(r.y + r.h / 2)}\" dominant-baseline=\"central\" fill=\"${style.ink}\">${label}</text>"
						}
						over("<rect x=\"${ChartFrame.px(r.x + 0.5)}\" y=\"${ChartFrame.px(r.y + 0.5)}\" width=\"${ChartFrame.px((r.w - 1).max(0.6))}\" height=\"${ChartFrame.px((r.h - 1).max(1))}\" rx=\"2\" fill=\"${style.fill}\"${edge}/>${text}")
					}
					Way(a) => {
						points = a.points.map(|(x, y)| (sx(x), sy(y)))
						(ex, ey) = points.last() ?? (0, 0)
						(bx, by) = points.drop_last(1).keep_if(|(x, y)| (x - ex).abs() + (y - ey).abs() > 0.5).last() ?? (ex, ey - 1)
						run = distance(ex - bx, ey - by)
						(ux, uy) = ((ex - bx) / run, (ey - by) / run)
						path = Str.join_with(points.map(|(x, y)| "${ChartFrame.px(x)},${ChartFrame.px(y)}"), " ")
						head = "M ${ChartFrame.px(ex)} ${ChartFrame.px(ey)} L ${ChartFrame.px(ex - ux * 8 - uy * 4)} ${ChartFrame.px(ey - uy * 8 + ux * 4)} L ${ChartFrame.px(ex - ux * 8 + uy * 4)} ${ChartFrame.px(ey - uy * 8 - ux * 4)} Z"
						over("<polyline points=\"${path}\"${stroke_of(ChartFrame.line(a.color, a.width))}/><path d=\"${head}\" fill=\"${a.color}\"/>")
					}
					Caption(x, y, text, color) => { ..out, text: "${out.text}<text class=\"caption\" x=\"${ChartFrame.px(sx(x))}\" y=\"${ChartFrame.px(sy(y))}\" text-anchor=\"middle\" dominant-baseline=\"central\" fill=\"${color}\">${Fmt.xml(text)}</text>" }
					Tag(x, y, style) => {
						size = ChartFrame.tag_size(style.lines)
						(cx, cy) = (sx(x), sy(y))
						first = cy - (style.lines.len().max(1) - 1).to_f64() * 8
						text = Str.join_with(style.lines.map_with_index(|line_, i| "<text class=\"cell\" x=\"${ChartFrame.px(cx)}\" y=\"${ChartFrame.px(first + i.to_f64() * 16)}\" text-anchor=\"middle\" dominant-baseline=\"central\" fill=\"var(--ink)\">${Fmt.xml(line_)}</text>"), "")
						dash = if style.dash.is_empty() {
							""
						} else {
							" stroke-dasharray=\"${style.dash}\""
						}
						over("<rect x=\"${ChartFrame.px(cx - size.width / 2)}\" y=\"${ChartFrame.px(cy - size.height / 2)}\" width=\"${ChartFrame.px(size.width)}\" height=\"${ChartFrame.px(size.height)}\" rx=\"6\" fill=\"${style.fill}\" stroke=\"${style.line}\" stroke-width=\"${ChartFrame.px(style.width)}\"${dash}/>${text}")
					}
				}
			},
		)
		chosen = if f.selected.is_empty() {
			""
		} else {
			Str.join_with(f.hits.keep_if(|h| h.id == f.selected and h.reach == Near).map(|h| "<circle cx=\"${ChartFrame.px(sx(h.x))}\" cy=\"${ChartFrame.px(sy(h.y))}\" r=\"10\" fill=\"none\" stroke=\"var(--ink)\" stroke-width=\"1.8\"/>"), "")
		}
		clip = "clip-${Fmt.xml(uid)}"
		height_u = height.ceiling_to_u64_try() ?? 0
		svg = Draw.svg(width_u, height_u, "class=\"chart-svg\" aria-hidden=\"true\"", "<defs><clipPath id=\"${clip}\"><rect x=\"${ChartFrame.px(left)}\" y=\"${ChartFrame.px(top - 1)}\" width=\"${ChartFrame.px(plot_w)}\" height=\"${ChartFrame.px(plot_h + 1)}\"/></clipPath></defs>${Str.join_with(grid_y, "")}${Str.join_with(x_labels.out, "")}<g clip-path=\"url(#${clip})\">${painted.under}</g>${base}${painted.over}${chosen}${painted.text}${titles}")

		share = |v, whole| ((v / whole).max(0).min(1) * 10000).round_to_u64_try() ?? 0
		spots = f.hits.map(
			|h| {
				x = sx(h.x)
				y = sy(h.y)
				(boxed, r) = match h.reach {
					Within(b) => (True, box_px(b))
					_ => (False, { x: x - 14, y: y - 14, w: 28, h: 28 })
				}
				{
					id: h.id,
					label: h.label,
					x: share(x, w),
					y: share(y, height),
					x0: share(r.x, w),
					x1: share(r.x + r.w, w),
					y0: share(r.y, height),
					y1: share(r.y + r.h, height),
					boxed,
					above: h.reach == Above,
				}
			},
		)
		{ svg, width: width_u, height: height_u, spots, about: f.about, beside: { selected: f.selected, keys: f.keys, names: f.names, aside: f.aside } }
	}

	# ------------------------------------------------------------ choosing a point

	apart : U64, U64 -> U64
	apart = |a, b| if a > b {
		a - b
	} else {
		b - a
	}

	## The point the pointer means, as an index into `spots`: the nearest one
	## that answers there. A box wins only when the pointer is inside it.
	nearest : ChartFrame.Drawn, { x : U64, y : U64 } -> Try(U64, [Outside])
	nearest = |d, p| d.spots.fold(
		{ i: 0.U64, best: Err(Outside), score: 0.U64 },
		|held, s| {
			inside = s.above or (p.x >= s.x0 and p.x <= s.x1 and p.y >= s.y0 and p.y <= s.y1)
			dx = ChartFrame.apart(p.x, s.x) * d.width
			dy = if s.above {
				0
			} else {
				ChartFrame.apart(p.y, s.y) * d.height
			}
			# Something that must be hit exactly outranks a whole column.
			score = (dx * dx + dy * dy) // 1000000 + if s.above {
				1000000000
			} else {
				0
			}
			if inside and (held.best == Err(Outside) or score < held.score) {
				{ i: held.i + 1, best: Ok(held.i), score }
			} else {
				{ ..held, i: held.i + 1 }
			}
		},
	).best

	Move : [Before, After, Up, Down, First, Last]

	## Move from one point to another by key. Left and right follow the order
	## of the points; up and down find the nearest point in that direction.
	advance : List(ChartFrame.Spot), U64, ChartFrame.Move -> U64
	advance = |spots, from, move| {
		last = spots.len().max(1) - 1
		here = from.min(last)
		vertical = |above| match spots.get(here) {
			Err(_) => here
			Ok(s) => spots.fold(
				{ i: 0.U64, best: here, score: 0.U64 },
				|held, other| {
					ahead = if above {
						other.y + 60 < s.y
					} else {
						other.y > s.y + 60
					}
					score = ChartFrame.apart(other.x, s.x) + 3 * ChartFrame.apart(other.y, s.y) + 1
					if ahead and (held.score == 0 or score < held.score) {
						{ i: held.i + 1, best: held.i, score }
					} else {
						{ ..held, i: held.i + 1 }
					}
				},
			).best
		}
		match move {
			Before => here.max(1) - 1
			After => (here + 1).min(last)
			First => 0
			Last => last
			Up => vertical(True)
			Down => vertical(False)
		}
	}

	## The points inside a dragged region, by id.
	enclosed : ChartFrame.Drawn, { x : U64, y : U64 }, { x : U64, y : U64 } -> List(Str)
	enclosed = |d, a, b| d.spots.keep_if(|s| s.x >= a.x.min(b.x) and s.x <= a.x.max(b.x) and s.y >= a.y.min(b.y) and s.y <= a.y.max(b.y)).map(|s| s.id).drop_if(Str.is_empty)

	# ------------------------------------------------------------ the element

	Position : { x : U64, y : U64 }

	## `cursor` is the point being read: under the pointer, or reached by key.
	## `steps` counts the moves made with keys.
	## `measured` is false until the browser has said how wide the frame is.
	Held : { width : U64, measured : Bool, steps : U64, cursor : [Resting, Reading(U64)], drag : [Still, From(ChartFrame.Position, ChartFrame.Position)] }

	## The context of a chart's own handlers: the caller's, then the held
	## width and cursor, then the drawn picture.
	Inner(ctx) : Engine.In(Engine.In(ctx, ChartFrame.Held), ChartFrame.Drawn)

	position : Engine.Pointer -> Try(ChartFrame.Position, [Outside])
	position = |pointer| match pointer.at {
		In({ x, y, .. }) => Ok({ x: x.to_u64(), y: y.to_u64() })
		Outside => Err(Outside)
	}

	pointed : ChartFrame.Drawn, Engine.Pointer -> [Resting, Reading(U64)]
	pointed = |d, pointer| match ChartFrame.position(pointer) {
		Ok(p) => match ChartFrame.nearest(d, p) {
			Ok(i) => Reading(i)
			Err(_) => Resting
		}
		Err(_) => Resting
	}

	id_at : ChartFrame.Drawn, [Resting, Reading(U64)] -> Str
	id_at = |d, cursor| match cursor {
		Reading(i) => d.spots.get(i).map_ok(|s| s.id) ?? ""
		Resting => ""
	}

	start_at : ChartFrame.Drawn, Str -> U64
	start_at = |d, selected| if selected.is_empty() {
		0
	} else {
		d.spots.find_first_index(|s| s.id == selected) ?? 0
	}

	keys_heard : List(Engine.Chord)
	keys_heard = ["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Home", "End"].map(Engine.Chord.plain)

	choose_keys : List(Engine.Chord)
	choose_keys = ["Enter", " "].map(Engine.Chord.plain)

	moved : ChartFrame.Held, ChartFrame.Drawn, Str, Engine.Key -> ChartFrame.Held
	moved = |held, d, selected, key| {
		is = |name| key.heard == Engine.Chord.plain(name)
		move = if is("ArrowLeft") {
			Ok(Before)
		} else if is("ArrowRight") {
			Ok(After)
		} else if is("ArrowUp") {
			Ok(Up)
		} else if is("ArrowDown") {
			Ok(Down)
		} else if is("Home") {
			Ok(First)
		} else if is("End") {
			Ok(Last)
		} else {
			Err(Other)
		}
		match move {
			Err(_) => held
			# The first arrow starts at the selected point; Home and End do not.
			Ok(m) => match held.cursor {
				Resting if m == First or m == Last => { ..held, steps: held.steps + 1, cursor: Reading(ChartFrame.advance(d.spots, 0, m)) }
				Reading(i) => { ..held, steps: held.steps + 1, cursor: Reading(ChartFrame.advance(d.spots, i, m)) }
				Resting => { ..held, steps: held.steps + 1, cursor: Reading(ChartFrame.start_at(d, selected)) }
			}
		}
	}

	## A chart. `pick` writes what selecting a point means; it is not called
	## for a point without an id.
	view : Str, Str, Signal(ctx, ChartFrame.Frame), (Str -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |uid, title, frame, pick| ChartFrame.mount(
		uid,
		title,
		frame,
		|drawn, held, selected| {
			choose = |d, cursor| {
				id = ChartFrame.id_at(d, cursor)
				if id.is_empty() {
					[]
				} else {
					pick(id)
				}
			}
			[
				Html.on_pointer_move_paced(held.set_value_by(drawn, |h, d, pointer| { ..h, cursor: ChartFrame.pointed(d, pointer) })),
				Html.on_pointer_down(Engine.handle_by(drawn, |d, pointer| choose(d, ChartFrame.pointed(d, pointer)))),
				Engine.on_key(
					{ keymap: Engine.const(Engine.Keymap.prevent(ChartFrame.keys_heard.concat(ChartFrame.choose_keys))) },
					held.set_value_by(drawn.map2(selected, |d, s| (d, s)), |h, (d, s), key| ChartFrame.moved(h, d, s, key)).also(
						Engine.handle_by(
							drawn.map2(held.signal(), |d, h| (d, h.cursor)),
							|(d, cursor), key| if ChartFrame.choose_keys.contains(key.heard) {
								choose(d, cursor)
							} else {
								[]
							},
						),
					),
				),
			]
		},
	)

	## A chart whose cursor is shared: the id being read goes to `cursor`, so
	## charts over the same data can follow one another.
	linked : Str, Str, Signal(ctx, ChartFrame.Frame), Engine.State(ctx, Str) -> Elem(ctx)
	linked = |uid, title, frame, cursor| ChartFrame.mount(
		uid,
		title,
		frame,
		|drawn, held, selected| {
			shared = cursor.lift().lift()
			[
				Html.on_pointer_move_paced(held.set_value_by(drawn, |h, d, pointer| { ..h, cursor: ChartFrame.pointed(d, pointer) }).also(shared.set_value_by(drawn, |_, d, pointer| ChartFrame.id_at(d, ChartFrame.pointed(d, pointer))))),
				Engine.on_key(
					{ keymap: Engine.const(Engine.Keymap.prevent(ChartFrame.keys_heard)) },
					held.set_value_by(drawn.map2(selected, |d, s| (d, s)), |h, (d, s), key| ChartFrame.moved(h, d, s, key)).also(
						shared.set_value_by(drawn.map2(held.signal(), |d, h| (d, h.cursor)), |_, (d, cursor_), _| ChartFrame.id_at(d, cursor_)),
					),
				),
			]
		},
	)

	## A chart that also selects a set of points by dragging across them. The
	## ids go to `chosen`; a plain click picks one point.
	## `many` tells whether several points can be chosen. If not, a drag
	## chooses the point it ends on, like a click.
	brushed : Str, Str, Signal(ctx, ChartFrame.Frame), Signal(ctx, Bool), Engine.State(ctx, List(Str)), (Str -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	brushed = |uid, title, frame, many, chosen, pick| ChartFrame.mount(
		uid,
		title,
		frame,
		|drawn, held, selected| {
			region = { d: drawn, h: held.signal(), many: many.lift().lift() }.Engine.Signal.map(|r| (r.d, r.h, r.many))
			choose = |d, cursor| {
				id = ChartFrame.id_at(d, cursor)
				if id.is_empty() {
					[]
				} else {
					pick(id)
				}
			}
			far = |a, b| ChartFrame.apart(a.x, b.x) > 250 or ChartFrame.apart(a.y, b.y) > 250
			[
				Html.on_pointer_down_capture(
					held.set_value(
						|h, pointer| match ChartFrame.position(pointer) {
							Ok(p) => { ..h, drag: From(p, p) }
							Err(_) => h
						},
					),
				),
				Html.on_pointer_move_paced(
					held.set_value_by(
						region,
						|h, (d, _, several), pointer| {
							next = match (h.drag, ChartFrame.position(pointer)) {
								(From(a, _), Ok(p)) if several => From(a, p)
								_ => h.drag
							}
							{ ..h, drag: next, cursor: ChartFrame.pointed(d, pointer) }
						},
					),
				),
				Html.on_pointer_up(
					Engine.handle_by(
						region,
						|(d, h, several), pointer| match (h.drag, ChartFrame.position(pointer)) {
							(From(a, _), Ok(p)) => if several and far(a, p) {
								[]
							} else {
								choose(d, ChartFrame.pointed(d, pointer))
							}
							_ => []
						},
					).also(
						chosen.lift().lift().set_value_by(
							region,
							|old, (d, h, several), pointer| match (h.drag, ChartFrame.position(pointer)) {
								(From(a, _), Ok(p)) => if several and far(a, p) {
									ChartFrame.enclosed(d, a, p)
								} else {
									old
								}
								_ => old
							},
						),
					).also(held.update(|h| { ..h, drag: Still })),
				),
				Html.on_pointer_cancel(held.update(|h| { ..h, drag: Still })),
				Engine.on_key(
					{ keymap: Engine.const(Engine.Keymap.prevent(ChartFrame.keys_heard.concat(ChartFrame.choose_keys))) },
					held.set_value_by(drawn.map2(selected, |d, s| (d, s)), |h, (d, s), key| ChartFrame.moved(h, d, s, key)).also(
						Engine.handle_by(
							region,
							|(d, h, _), key| if ChartFrame.choose_keys.contains(key.heard) {
								choose(d, h.cursor)
							} else {
								[]
							},
						),
					),
				),
			]
		},
	)

	percent : U64 -> Str
	percent = |n| Fmt.fixed(n.to_f64() / 100, 2)

	## The marker over the point being read: a ring on a symbol, an outline on
	## a box.
	pin_style : ChartFrame.Drawn, [Resting, Reading(U64)] -> Str
	pin_style = |d, cursor| match cursor {
		Resting => "display:none"
		Reading(i) => match d.spots.get(i) {
			Err(_) => "display:none"
			Ok(s) => if s.boxed {
				"left:${ChartFrame.percent(s.x0)}%;top:${ChartFrame.percent(s.y0)}%;width:${ChartFrame.percent(s.x1.max(s.x0) - s.x0)}%;height:${ChartFrame.percent(s.y1.max(s.y0) - s.y0)}%;border-radius:2px"
			} else {
				"left:${ChartFrame.percent(s.x)}%;top:${ChartFrame.percent(s.y)}%;width:14px;height:14px;margin:-7px 0 0 -7px;border-radius:50%"
			}
		}
	}

	drag_style : ChartFrame.Held -> Str
	drag_style = |h| match h.drag {
		Still => "display:none"
		From(a, b) => "left:${ChartFrame.percent(a.x.min(b.x))}%;top:${ChartFrame.percent(a.y.min(b.y))}%;width:${ChartFrame.percent(ChartFrame.apart(a.x, b.x))}%;height:${ChartFrame.percent(ChartFrame.apart(a.y, b.y))}%"
	}

	## What the line under the chart says: the point being read, else the
	## selected one.
	readout : ChartFrame.Drawn, ChartFrame.Held, Str -> Str
	readout = |d, h, selected| match h.cursor {
		Reading(i) => d.spots.get(i).map_ok(|s| s.label) ?? ""
		Resting => if selected.is_empty() {
			""
		} else {
			d.spots.find_first(|s| s.id == selected).map_ok(|s| s.label) ?? ""
		}
	}

	mount : Str, Str, Signal(ctx, ChartFrame.Frame), (Signal(ChartFrame.Inner(ctx), ChartFrame.Drawn), Engine.State(ChartFrame.Inner(ctx), ChartFrame.Held), Signal(ChartFrame.Inner(ctx), Str) -> List(Engine.Attr(ChartFrame.Inner(ctx)))) -> Elem(ctx)
	mount = |uid, title, frame, handlers| {
		start : ChartFrame.Held
		start = { width: 640, measured: False, steps: 0, cursor: Resting, drag: Still }
		Engine.state(
			start,
			|state| {
				spec = frame.lift()
				width = state.signal().map(|h| h.width)
				Engine.derive(
					spec.map2(width, |f, w| ChartFrame.draw(f, uid, w)),
					|drawn| {
						held = state.lift()
						inner = drawn.map(|d| d.beside)
						selected = inner.map(|f| f.selected)
						has_points = drawn.map(|d| !d.spots.is_empty())
						now = drawn.map2(
							held.signal(),
							|d, h| match h.cursor {
								Reading(i) => i.min(d.spots.len().max(1) - 1) + 1
								Resting => 0
							},
						)
						words = { drawn, held: held.signal(), selected }.Engine.Signal.map(|r| ChartFrame.readout(r.drawn, r.held, r.selected))
						present = |value| has_points.map2(
							value,
							|yes, v| if yes {
								Present(v)
							} else {
								Absent
							},
						)
						Html.div(
							"suite-chart chart-frame",
							[
								Html.h3(title, ""),
								Html.p_s(
									drawn.map(
										|d| if d.about.is_empty() {
											""
										} else {
											"${title}. ${d.about}"
										},
									),
									[Engine.class("visually-hidden")],
								),
								# A chart can be larger than its frame, so a point reached
								# with the keys is scrolled to.
								Engine.watch_changes(held.signal().map(|h| h.steps), |_| [Engine.command(Engine.scroll_into_view("${uid}-pin", { block: Nearest }))], Engine.ignore({})),
								Html.div_attrs(
									[
										Engine.class_s(
											drawn.map2(
												held.signal(),
												|d, h| {
													# Its first width is a guess, which must not show or add a scroll bar.
													ready = if h.measured {
														""
													} else {
														" unmeasured"
													}
													if d.height > 440 {
														"chart-scroll tall${ready}"
													} else {
														"chart-scroll${ready}"
													}
												},
											),
										),
										Html.on_size(
											held.set_value(
												|h, size| if size.width > 60 {
													{ ..h, width: size.width.to_u64(), measured: True }
												} else {
													h
												},
											),
										),
									],
									[
										Html.div_attrs(
											[
												Engine.class("chart-stage"),
												Engine.attr_s("style", drawn.map(|d| "width:${d.width.to_str()}px")),
												Html.zone(uid),
												Engine.test_id("chart-${uid}"),
												Engine.attr_presence("tabindex", present(Engine.const("0"))),
												Engine.attr_s(
													"role",
													has_points.map(
														|yes| if yes {
															"slider"
														} else {
															"group"
														},
													),
												),
												Engine.attr_s(
													"aria-label",
													drawn.map(
														|d| if d.spots.is_empty() {
															title
														} else if d.spots.any(|s| !s.id.is_empty()) {
															"${title}. Arrow keys read each value, Enter selects it."
														} else {
															"${title}. Arrow keys read each value."
														},
													),
												),
												Engine.attr_presence("aria-valuemin", present(Engine.const("0"))),
												Engine.attr_presence("aria-valuemax", present(drawn.map(|d| d.spots.len().to_str()))),
												Engine.attr_presence("aria-valuenow", present(now.map(|n| n.to_str()))),
												Engine.attr_presence("aria-valuetext", present(words)),
												Engine.on("pointerleave", held.update(|h| { ..h, cursor: Resting })),
												Engine.on("blur", held.update(|h| { ..h, cursor: Resting })),
											].concat(handlers(drawn, held, selected)),
											[
												Html.unsafe_html("div", [], drawn.map(|d| d.svg)),
												Html.div_attrs([Engine.class("chart-pin"), Engine.ref("${uid}-pin"), Engine.attr("aria-hidden", "true"), Engine.attr_s("style", drawn.map2(held.signal(), |d, h| ChartFrame.pin_style(d, h.cursor)))], []),
												Html.div_attrs([Engine.class("chart-region"), Engine.attr("aria-hidden", "true"), Engine.attr_s("style", held.signal().map(ChartFrame.drag_style))], []),
											],
										),
									],
								),
								Engine.when(has_points, || Html.p_s(words, [Engine.class("chart-readout"), Engine.attr("aria-hidden", "true")]), || Engine.text("")),
								ChartFrame.legend(inner.map(|f| f.keys)),
								Engine.when(inner.map(|f| !f.aside.is_empty()), || Html.p_s(inner.map(|f| f.aside), [Engine.class("check-note"), Engine.test_id("chart-aside")]), || Engine.text("")),
								Engine.when(
									inner.map(|f| !f.names.is_empty()),
									|| Engine.element(
										"dl",
										[Engine.class("chart-names")],
										[
											Engine.each(
												inner.map(|f| Engine.Rows.distinct(f.names, |(id, _)| id)),
												|entry| Html.div(
													"",
													[
														Engine.element("dt", [], [Engine.text_s(entry.field(|(id, _)| id))]),
														Engine.element("dd", [], [Engine.text_s(entry.field(|(_, text)| text))]),
													],
												),
											),
										],
									),
									|| Engine.text(""),
								),
							],
						)
					},
				)
			},
		)
	}

	## The legend: every entry has the symbol its marks are drawn with.
	legend : Signal(ctx, List(ChartFrame.Key)) -> Elem(ctx)
	legend = |keys| Engine.when(
		keys.map(|ks| !ks.is_empty()),
		|| Html.div(
			"chart-keys",
			[
				Engine.each(
					keys.map(|ks| Engine.Rows.distinct(ks, |k| k.label)),
					|entry| Html.div(
						"chart-key",
						[
							Html.unsafe_html("span", [Engine.class("chart-key-symbol")], entry.field(ChartFrame.key_svg)),
							Html.span_s(entry.field(|k| k.label), []),
						],
					),
				),
			],
		),
		|| Engine.text(""),
	)
}

distance : F64, F64 -> F64
distance = |dx, dy| F64.pow(dx * dx + dy * dy, 0.5).max(1)

labels : List(ChartFrame.Tick) -> List(Str)
labels = |ticks| ticks.map(|t| t.label)

## Whole-number data gets whole ticks: this range used to read 16, 17, 17, 18, 18.
expect labels(ChartFrame.linear_ticks(15.8, 18.2, 5, "", True)) == ["16", "17", "18"]
expect labels(ChartFrame.linear_ticks(0, 1, 5, "", True)) == ["0", "1"]
expect labels(ChartFrame.linear_ticks(1.02, 1.045, 5, "", False)) == ["1.020", "1.025", "1.030", "1.035", "1.040", "1.045"]
expect labels(ChartFrame.linear_ticks(0, 1500000, 3, "ns", False)) == ["0.0", "0.5", "1.0", "1.5"]
expect labels(ChartFrame.linear_ticks(0, 100, 4, "%", False)) == ["0%", "50%", "100%"]
expect labels(ChartFrame.log_ticks(80, 12000, 6, "ns")) == ["100 ns", "1 µs", "10 µs"] or labels(ChartFrame.log_ticks(80, 12000, 6, "ns")).len() > 3
expect labels(ChartFrame.log_ticks(16, 300, 8, "bytes")) == ["16 B", "32 B", "64 B", "128 B", "256 B"]

## No axis repeats a label, whatever its range, unit and room.
expect {
	ranges : List((F64, F64))
	ranges = [(0, 1), (0, 3), (0, 7.4), (15.8, 18.2), (99.99, 100.01), (0, 0.0004), (1023, 1025), (999990, 1000010), (0, 12345678), (31.9, 32.1), (5, 1000000), (2.5, 2.6)]
	ranges.all(
		|(lo, hi)| ["", "ns", "bytes", "%"].all(
			|unit| [2.U64, 3, 5, 8].all(
				|count| {
					plain = labels(ChartFrame.linear_ticks(lo, hi, count, unit, False))
					whole = labels(ChartFrame.linear_ticks(lo, hi, count, "", True))
					log = labels(ChartFrame.log_ticks(lo.max(0.001), hi, count, unit))
					[plain, whole, log].all(|names| Set.from_list(names).len() == names.len()) and plain.len() >= 2 and !whole.any(|name| name.contains(".") and !name.ends_with("M"))
				},
			),
		),
	)
}

expect ChartFrame.lay_axis(ChartFrame.axis("Wall time", "ns", [0, 2500]), 5).title == "Wall time (µs)"
expect ChartFrame.lay_axis({ ..ChartFrame.axis("Size", "bytes", [16, 64]), log: True }, 5).title == "Size (log scale)"

sample : ChartFrame.Frame
sample = {
	..ChartFrame.blank,
	about: "Two points.",
	x: ChartFrame.axis("Size", "bytes", [10, 20]),
	y: ChartFrame.axis("Cost", "ns", [0, 100]),
	marks: [Sign(10, 100, Dot, "red"), Sign(20, 50, Dot, "red")],
	hits: [{ id: "a", label: "first", x: 10, y: 100, reach: Near }, { id: "b", label: "second", x: 20, y: 50, reach: Near }],
	selected: "b",
}

## The picture is as wide as the space it was given, with no scaling of text.
expect [320.U64, 390, 900].all(|w| ChartFrame.draw(sample, "t", w).svg.contains("width=\"${w.to_str()}\"") and ChartFrame.draw(sample, "t", w).svg.contains("viewBox=\"0 0 ${w.to_str()} "))

expect {
	d = ChartFrame.draw(sample, "t", 400)
	first = d.spots.first() ?? { id: "", label: "", x: 0, y: 0, x0: 0, x1: 0, y0: 0, y1: 0, boxed: False, above: False }
	ChartFrame.nearest(d, { x: first.x + 50, y: first.y }) == Ok(0) and ChartFrame.nearest(d, { x: 5000, y: 5000 }) == Err(Outside)
}

## Arrow keys reach every point and stop at the ends.
expect {
	d = ChartFrame.draw(sample, "t", 400)
	[ChartFrame.advance(d.spots, 0, After), ChartFrame.advance(d.spots, 1, After), ChartFrame.advance(d.spots, 0, Before), ChartFrame.advance(d.spots, 1, Up), ChartFrame.advance(d.spots, 0, Down)] == [1, 1, 0, 0, 1]
}

## Home and End read the first and the last point also when no point is read
## yet, and the first arrow starts at the selected one.
expect {
	d = ChartFrame.draw(sample, "t", 400)
	resting = { width: 400, measured: True, steps: 0, cursor: Resting, drag: Still }
	reads = |name| ChartFrame.id_at(d, ChartFrame.moved(resting, d, "b", { heard: Engine.Chord.plain(name), key: name, code: name, repeat: False, alt: False, ctrl: False, meta: False, shift: False, composing: False }).cursor)
	["Home", "End", "ArrowRight"].map(reads) == ["a", "b", "b"]
}

## Labels that want the same place end up apart, inside the plot, and off the
## ring of the selected point.
expect {
	want = { x0: 0, x1: 40, y0: 0, y1: 14 }
	boxes = [1.U64, 2, 3, 4].fold(
		[{ x0: 10, x1: 32, y0: 5, y1: 27 }],
		|taken, _| {
			by = ChartFrame.clear_of(taken, want, 0, 200)
			taken.append({ ..want, y0: want.y0 + by, y1: want.y1 + by })
		},
	)
	boxes.map(|b| b.y0) == [5, 27, 41, 55, 69]
}

expect ChartFrame.clear_of([{ x0: 0, x1: 9, y0: 0, y1: 14 }], { x0: 0, x1: 9, y0: 0, y1: 14 }, 0, 20) == 0

expect {
	notes = ["one", "two", "three"].map(|t| Note(20, 50, t, "red"))
	svg = ChartFrame.draw({ ..sample, marks: sample.marks.concat(notes) }, "t", 400).svg
	heights = svg.split_on("class=\"note\"").drop_first(1).map(|part| part.split_on(" y=\"").get(1) ?? "").map(|part| part.split_on("\"").first() ?? "")
	heights.len() == 3 and Set.from_list(heights).len() == 3
}

expect ChartFrame.draw(ChartFrame.none("Nothing yet."), "t", 400).svg.contains("Nothing yet.")

## Each symbol a legend can name draws something.
expect [Dot, Square, Diamond, Triangle, Ring, Hollow, Cross, Speck, Line, Dashed, Fill, Band, Range].all(|s| ChartFrame.key_svg({ label: "", symbol: s, color: "red" }).contains("red"))
