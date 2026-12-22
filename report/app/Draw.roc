import Profile
import Flame
import Fmt
import Stats

## SVG markup for the report's pictures, built as text. The page imports
## each picture whole (`Html.unsafe_html`), so thousands of boxes cost one
## DOM replacement rather than thousands of engine nodes; pointer reports
## on the wrapper's zone are hit-tested in Roc (`Flame.hit`).
Draw := [].{

	## A picture drawn at its own size, so that its text and lines are as large
	## as they say. Every picture of the report starts here.
	svg : U64, U64, Str, Str -> Str
	svg = |width, height, attributes, body| {
		(w, h) = (width.to_str(), height.to_str())
		"<svg width=\"${w}\" height=\"${h}\" viewBox=\"0 0 ${w} ${h}\" ${attributes}>${body}</svg>"
	}

	row_h : U64
	row_h = 18

	## A stable small number from a name, to vary shades within a kind.
	shade : Str -> U64
	shade = |s| s.to_utf8().fold(7, |h, b| (h * 31 + b.to_u64()) % 1000003) % 18

	color : Flame.Fn -> Str
	color = |f| {
		v = Draw.shade(f.name)
		match f.kind {
			Roc => "hsl(${(18 + v).to_str()},85%,${(58 + v // 2).to_str()}%)"
			Platform => "hsl(${(205 + v).to_str()},60%,${(66 + v // 2).to_str()}%)"
			Builtin => "hsl(${(120 + v).to_str()},45%,${(62 + v // 2).to_str()}%)"
			Runtime => "hsl(${(265 + v).to_str()},45%,${(70 + v // 2).to_str()}%)"
			Host => "hsl(0,0%,${(70 + v // 2).to_str()}%)"
			Instrumentation => "hsl(175,30%,${(80 + v // 3).to_str()}%)"
			Unknown => "hsl(40,25%,${(64 + v // 2).to_str()}%)"
		}
	}

	px : F64 -> Str
	px = |x| Fmt.fixed(x, 1).replace_each(",", "")

	## The flame graph (an icicle: the root at the top) for laid-out boxes,
	## `width` pixels wide.
	flame : Flame.Tree, List(Flame.Rect), U64 -> Str
	flame = |t, rects, width| Draw.flame_focused(t, rects, width, "")

	## The flame graph with one function (by `Flame.key`) picked out: its
	## boxes outlined, every other box faded. An empty `focus` fades none.
	flame_focused : Flame.Tree, List(Flame.Rect), U64, Str -> Str
	flame_focused = |t, rects, width, focus| {
		w = width.to_f64()
		rows = rects.fold(0, |m, r| if (r.depth > m) r.depth else m) + 1
		h = rows * Draw.row_h
		body = rects.fold(
			"",
			|acc, r| {
				f = Flame.fn_of(t, r.node)
				x = r.x * w
				bw = r.w * w
				y = (r.depth * Draw.row_h).to_str()
				cls = if (focus.is_empty() or r.node == 0) "" else if (Flame.fn_key(f) == focus) " class=\"focus\"" else " class=\"dim\""
				box = "<rect${cls} x=\"${Draw.px(x)}\" y=\"${y}\" width=\"${Draw.px(if (bw > 1) bw - 0.5 else 0.5)}\" height=\"${(Draw.row_h - 1).to_str()}\" fill=\"${Draw.color(f)}\"/>"
				label =
					if bw >= 24 {
						chars = ((bw - 6) / 6.6).round_to_u64_try() ?? 0
						"<text${cls} x=\"${Draw.px(x + 3)}\" y=\"${(r.depth * Draw.row_h + 12).to_str()}\">${Fmt.xml(Fmt.clip(f.name, chars))}</text>"
					} else {
						""
					}
				"${acc}${box}${label}"
			},
		)
		Draw.svg(width, h, "class=\"flame-svg\"", body)
	}
}

expect {
	svg = Draw.flame(
		{ fns: [{ name: "a<b", mod_name: "m", kind: Roc }], node_fn: [Flame.root_fn, 0], parent: [0, 0], depth: [0, 1], total: [2, 2], self: [0, 2], children: [[1], []], max_depth: 1, grand_total: 2 },
		[{ node: 0, x: 0, w: 1, depth: 0 }, { node: 1, x: 0, w: 0.5, depth: 1 }],
		200,
	)
	svg.contains("a&lt;b") and svg.contains("height=\"36\"") and svg.contains("width=\"99.5\"")
}

expect Draw.color({ name: "x", mod_name: "", kind: Host }).starts_with("hsl(0,0%")
