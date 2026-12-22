// What a reader needs from every page, checked on the rendered page without
// comparing pictures. `audit` runs inside the page and returns one
// `{ rule, at, detail }` for each defect.

/** The least contrast between text and what is behind it. */
export const least_contrast = 4.5;
/** The smallest text in a chart, in CSS pixels as drawn. */
export const least_chart_text = 10;

function audit({ least_contrast, least_chart_text }) {
  const defects = [];
  const seen = new Set();
  const report = (rule, at, detail) => {
    const key = `${rule}|${at}|${detail}`;
    if (!seen.has(key)) defects.push({ rule, at, detail });
    seen.add(key);
  };
  const short = (text) => { const line = text.replace(/\s+/g, " ").trim(); return line.length > 48 ? `${line.slice(0, 47)}…` : line; };
  const name = (element) => {
    const own = (e) => e.dataset?.testid ? `[data-testid=${e.dataset.testid}]` : e.tagName.toLowerCase() + [...e.classList].map((c) => `.${c}`).join("");
    const named = element.classList.length || element.dataset?.testid ? null : element.parentElement?.closest("[class],[data-testid]");
    return named ? `${own(named)} ${own(element)}` : own(element);
  };
  const visible = (element) => {
    if (!element.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return false;
    const box = element.getBoundingClientRect();
    return box.width > 1 && box.height > 1;
  };

  // The page is no wider than the window.
  const width = document.documentElement.clientWidth;
  if (document.documentElement.scrollWidth > width + 1) {
    const clipped = (e) => { for (let p = e.parentElement; p && p !== document.body; p = p.parentElement) if (getComputedStyle(p).overflowX !== "visible") return true; return false; };
    const past = [...document.body.querySelectorAll("*")].filter((e) => visible(e) && e.getBoundingClientRect().right > width + 1 && !clipped(e));
    const widest = past.sort((a, b) => b.getBoundingClientRect().right - a.getBoundingClientRect().right)[0];
    report("overflow", widest ? name(widest) : "page", `the page is ${document.documentElement.scrollWidth}px wide in a ${width}px window`);
  }

  // Every text node a reader can see, with the element that styles it.
  const texts = [];
  const walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  while (walk.nextNode()) {
    const node = walk.currentNode;
    const element = node.parentElement;
    if (!node.data.trim() || element.closest("script,style,noscript,title,option")) continue;
    if (visible(element)) texts.push({ node, element });
  }

  // No word in a table cell is broken across lines.
  for (const { node, element } of texts) {
    if (!element.closest("td,th,[role=cell],[role=columnheader],[role=gridcell]")) continue;
    for (const match of node.data.matchAll(/[^\s\-‐/\\]{2,}/g)) {
      // A digest or path longer than a line has nowhere better to break.
      if (match[0].length > 40) continue;
      const range = document.createRange();
      range.setStart(node, match.index);
      range.setEnd(node, match.index + match[0].length);
      const lines = new Set([...range.getClientRects()].filter((r) => r.width > 0).map((r) => Math.round(r.top)));
      if (lines.size > 1) report("broken word", name(element.closest("td,th,[role]") ?? element), `"${match[0]}" is split over ${lines.size} lines`);
    }
  }

  // Colours, read back from a canvas so that any CSS colour works.
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = 1;
  const paint = canvas.getContext("2d", { willReadFrequently: true });
  const known = new Map();
  const rgba = (css) => {
    if (!known.has(css)) {
      paint.clearRect(0, 0, 1, 1);
      paint.fillStyle = "#000";
      paint.fillStyle = css;
      paint.fillRect(0, 0, 1, 1);
      const [r, g, b, a] = paint.getImageData(0, 0, 1, 1).data;
      known.set(css, [r, g, b, a / 255]);
    }
    return known.get(css);
  };
  const over = ([r, g, b, a], [x, y, z]) => [r * a + x * (1 - a), g * a + y * (1 - a), b * a + z * (1 - a)];
  const luminance = (rgb) => { const [r, g, b] = rgb.map((v) => { v /= 255; return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4; }); return 0.2126 * r + 0.7152 * g + 0.0722 * b; };
  const contrast = (a, b) => { const [high, low] = [luminance(a), luminance(b)].sort((x, y) => y - x); return (high + 0.05) / (low + 0.05); };
  const page = rgba(getComputedStyle(document.documentElement).colorScheme.includes("dark") ? "#121212" : "#ffffff").slice(0, 3);
  /** What is painted behind an HTML element, and how opaque its box is. */
  const behind = (element) => {
    const layers = [];
    let opacity = 1;
    for (let e = element; e; e = e.parentElement) {
      const style = getComputedStyle(e);
      opacity *= Number(style.opacity);
      if (style.backgroundImage !== "none" && !style.backgroundImage.startsWith("url")) return null;
      layers.push(rgba(style.backgroundColor));
    }
    return { opacity, colour: layers.reduceRight((under, layer) => over(layer, under), page) };
  };
  /** The shapes drawn before `text` and under its middle, on top of the page. */
  const beneath = (svg, text) => {
    const box = text.getBoundingClientRect();
    const point = new DOMPoint(box.x + box.width / 2, box.y + box.height / 2);
    let colour = behind(svg.parentElement)?.colour;
    if (!colour) return null;
    colour = over(rgba(getComputedStyle(svg).backgroundColor), colour);
    for (const shape of svg.querySelectorAll("rect,circle,ellipse,path,polygon")) {
      if (!(shape.compareDocumentPosition(text) & Node.DOCUMENT_POSITION_FOLLOWING)) continue;
      if (shape.closest("defs,clipPath,mask,pattern,marker")) continue;
      const style = getComputedStyle(shape);
      if (style.fill === "none" || style.visibility !== "visible" || style.display === "none") continue;
      const matrix = shape.getScreenCTM();
      if (!matrix || !shape.isPointInFill(point.matrixTransform(matrix.inverse()))) continue;
      if (style.fill.startsWith("url")) return null;
      let alpha = Number(style.fillOpacity);
      for (let e = shape; e && e !== svg; e = e.parentElement) alpha *= Number(getComputedStyle(e).opacity);
      const [r, g, b, a] = rgba(style.fill);
      colour = over([r, g, b, a * alpha], colour);
    }
    return colour;
  };

  const called = (svg) => `chart "${short(svg.getAttribute("aria-label") ?? svg.closest("[aria-label]")?.getAttribute("aria-label") ?? name(svg))}"`;
  const charts = new Map();
  for (const { node, element } of texts) {
    if (element.closest(":disabled,[aria-disabled=true]")) continue;
    const svg = element.closest("svg");
    const style = getComputedStyle(element);
    let ground, ink;
    if (svg) {
      const line = element.closest("text") ?? element;
      const matrix = line.getScreenCTM();
      const size = parseFloat(style.fontSize) * Math.hypot(matrix.a, matrix.b);
      if (size < least_chart_text - 0.05) report("chart text", called(svg), `"${short(node.data)}" is drawn ${size.toFixed(1)}px high; the least is ${least_chart_text}px`);
      charts.set(svg, [...(charts.get(svg) ?? []), line]);
      ground = beneath(svg, line);
      let alpha = Number(style.fillOpacity);
      for (let e = element; e; e = e.parentElement) alpha *= Number(getComputedStyle(e).opacity);
      const [r, g, b, a] = rgba(style.fill);
      ink = [r, g, b, a * alpha];
    } else {
      const box = behind(element);
      if (box) {
        ground = box.colour;
        const [r, g, b, a] = rgba(style.color);
        ink = [r, g, b, a * box.opacity];
      }
    }
    if (!ground) continue;
    const ratio = contrast(over(ink, ground), ground);
    if (ratio < least_contrast - 0.005) report("contrast", svg ? called(svg) : name(element), `"${short(node.data)}" has ${ratio.toFixed(2)}:1; the least is ${least_contrast}:1`);
  }

  // An axis never repeats a label. Its labels are numbers that share a line,
  // are evenly spaced and never turn back; the values of a bar chart are not.
  for (const [svg, lines] of charts) {
    const ticks = [...new Set(lines)].map((line) => {
      const box = line.getBoundingClientRect();
      const text = line.textContent.trim();
      const number = /^[-+−]?(\d[\d,]*\.?\d*|\.\d+)\s*([kKMGBT]?)\s*[^\d\s]{0,3}$/.exec(text);
      const scale = { k: 1e3, K: 1e3, M: 1e6, G: 1e9, B: 1e9, T: 1e12 }[number?.[2]] ?? 1;
      return { text, value: number ? Number(number[1].replaceAll(",", "")) * scale : NaN, row: Math.round(box.bottom), left: Math.round(box.left), right: Math.round(box.right), x: box.x + box.width / 2, y: box.y + box.height / 2, axis: line.closest("[data-axis]")?.dataset.axis };
    });
    const check = (labels, along) => {
      if (labels.length < 3) return;
      labels.sort((a, b) => a[along] - b[along]);
      const gaps = labels.slice(1).map((label, i) => label[along] - labels[i][along]);
      const values = labels.map((label) => label.value);
      const even = Math.max(...gaps) - Math.min(...gaps) <= 4;
      const onward = values.every((v, i) => i === 0 || v >= values[i - 1]) || values.every((v, i) => i === 0 || v <= values[i - 1]);
      if (!labels[0].axis && !(even && onward && values[0] !== values.at(-1))) return;
      const twice = labels.find((label, i) => i > 0 && label.text === labels[i - 1].text);
      if (twice) report("axis labels", called(svg), `"${twice.text}" is repeated in ${labels.map((l) => l.text).join(", ")}`);
    };
    const group = (key, among) => { const groups = new Map(); for (const tick of among) groups.set(tick[key], [...(groups.get(tick[key]) ?? []), tick]); return [...groups.values()]; };
    for (const labels of group("axis", ticks.filter((t) => t.axis))) check(labels, labels[0].axis === "y" ? "y" : "x");
    const loose = ticks.filter((t) => !t.axis && !Number.isNaN(t.value));
    for (const labels of group("row", loose)) check(labels, "x");
    for (const labels of [...group("right", loose), ...group("left", loose)]) check(labels, "y");
  }

  // The states of a graph are rounded boxes around their names. No two share
  // a name, and neither the boxes nor the names in them overlap.
  for (const svg of charts.keys()) {
    const nodes = graph_nodes(svg);
    nodes.forEach((a, i) => {
      for (const b of nodes.slice(i + 1)) {
        if (a.text === b.text) report("state names", called(svg), `two states are both called "${short(a.text)}"`);
        const wide = Math.min(a.right, b.right) - Math.max(a.left, b.left);
        const high = Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top);
        if (wide > 1 && high > 1) report("state overlap", called(svg), `"${short(a.text)}" and "${short(b.text)}" overlap by ${wide.toFixed(0)}x${high.toFixed(0)}px`);
      }
    });
  }
  return defects;
}

/** The states of a graph: rounded boxes with their names in their middles, in
    a chart that joins them with lines. A name may take several lines. */
export function graph_nodes(svg) {
  const joined = [...svg.querySelectorAll("path,line,polyline")].some((line) => {
    const style = getComputedStyle(line);
    return !line.closest("defs,.grid") && !line.matches(".grid,.base") && style.stroke !== "none" && (line.tagName === "line" || style.fill === "none");
  });
  if (!joined) return [];
  return [...svg.querySelectorAll("rect[rx]")].flatMap((rect) => {
    const box = rect.getBoundingClientRect();
    const lines = [];
    for (let e = rect.nextElementSibling; e?.tagName === "text"; e = e.nextElementSibling) {
      const words = e.getBoundingClientRect();
      const [x, y] = [words.x + words.width / 2, words.y + words.height / 2];
      if (Math.abs(x - box.x - box.width / 2) > 3 || y < box.top || y > box.bottom) break;
      lines.push({ text: e.textContent.trim(), words });
    }
    if (!lines.length || !rect.checkVisibility()) return [];
    const all = [box, ...lines.map((line) => line.words)];
    return [{ text: lines.map((line) => line.text).join(", "), left: Math.min(...all.map((b) => b.left)), right: Math.max(...all.map((b) => b.right)), top: Math.min(...all.map((b) => b.top)), bottom: Math.max(...all.map((b) => b.bottom)) }];
  });
}

export const audit_source = `(() => { ${graph_nodes}; return (${audit})(${JSON.stringify({ least_contrast, least_chart_text })}); })()`;
/** The names of the states drawn on the page. */
export const drawn_states_source = `(() => { ${graph_nodes}; return [...document.querySelectorAll("svg")].flatMap(graph_nodes).map((node) => node.text); })()`;
