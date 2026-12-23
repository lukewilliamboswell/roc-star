// What the page of a target says and leads to: what to do about a failure, the
// evidence for it, the links to other targets, and where the focus and the
// list are after a button. Nothing in a target may move once it is shown.
// browser.mjs runs this. It takes about 40 seconds: it opens each target that
// failed, stopped or came to no result.

export async function check_panes({ server, targets, page, look, until, settle, fail, views, at }) {
  const { send, evaluate } = page;
  const [wide, phone] = [views[0], views.find((v) => v.width < 500)];
  let here = "";
  const step = (name) => { here = name; at(name); };
  const holds = (what, found, expected) => { if (JSON.stringify(found) !== JSON.stringify(expected)) fail(here, what, `${JSON.stringify(found)}, not ${JSON.stringify(expected)}`); };
  const load = async (route = "") => {
    await send("Page.navigate", { url: "about:blank" });
    await send("Page.navigate", { url: route ? server.url.replace("#/suite", `#/${route}`) : server.url });
    await until(`!!document.querySelector('${route ? "[data-testid=check-next]" : "[data-testid=suite-target]"}')`);
    await settle();
  };
  const click = async (selector) => { await evaluate(`document.querySelector(${JSON.stringify(selector)}).click()`); await settle(); };
  const texts = (selector) => evaluate(`[...document.querySelectorAll(${JSON.stringify(selector)})].map((e) => e.textContent.trim())`);
  const focused = () => evaluate("(() => { const e = document.activeElement; return e.dataset.testid ?? e.tagName; })()");
  const two = (id) => String(id).padStart(2, "0");
  const views_of = { solve: "solve", model_explore: "model", model_mutants: "mutants", fuzz_mutants: "mutants", fuzz: "fuzz", profile: "profile", bench_workload: "bench", bench_scenario: "bench" };
  const route_to = (t) => `${views_of[t.kind]}/${t.target_id}`;
  const named = (name, kind) => targets.find((t) => t.name === name && t.kind === kind);

  await look(wide);
  // An example can reach a goal before the clock for random inputs starts.
  // The chart's spoken summary must count it even though it has no marker.
  step("a goal first reached by an example");
  const tidy = named("tidy is stable", "fuzz");
  const [goals] = await server.sql(`SELECT count(*) AS reached, count(first_elapsed_ms) AS timed FROM fuzz_goals WHERE target_id=${tidy.target_id} AND reached=1`);
  holds("reached and timed goals", [Number(goals.reached), Number(goals.timed)], [1, 0]);
  await load(route_to(tidy));
  const coverage = (await texts(".chart-frame .visually-hidden")).find((s) => s.startsWith("Code reached over time."));
  if (coverage && !coverage.includes("1 goal was reached.")) fail(here, "goal count", coverage);
  if (!coverage && (await server.sql(`SELECT 1 FROM fuzz_progress_ticks WHERE target_id=${tidy.target_id} AND cov_edges IS NOT NULL LIMIT 1`)).length) fail(here, "goal count", "the chart has no summary");
  for (const width of [phone.width, 320]) {
    await look({ ...phone, width });
    const layout = await evaluate(`(() => {
      const table = document.querySelector("[data-testid=check-evidence] .suite-table-wrap");
      const cells = [...table.querySelectorAll("tbody td")];
      return { available: table.clientWidth, required: table.scrollWidth,
        visible: cells.filter((c) => c.checkVisibility()).map((c) => c.textContent),
        widths: cells.map((c) => c.offsetWidth) };
    })()`);
    if (layout.required > layout.available || !layout.visible.includes("a line changed") || !layout.visible.includes("An example")) {
      fail(here, "goal and its source fit on the phone", `${width}px viewport: ${JSON.stringify(layout)}`);
    }
  }
  await look(wide);

  for (const target of targets.filter((t) => ["finding", "error", "inconclusive"].includes(t.status))) {
    step(`what to do about ${target.name}`);
    await load(route_to(target));
    const advice = await evaluate("(() => { const a = document.querySelector('[data-testid=check-advice]'); const c = document.querySelector('.check-commands'); return a && [a.textContent.trim(), !c || !!(a.compareDocumentPosition(c) & Node.DOCUMENT_POSITION_FOLLOWING)]; })()");
    if (!advice?.[0]) fail(here, "advice", "the page offers a command and does not say what to look at or decide");
    else if (!advice[1]) fail(here, "advice", "the command comes before the advice");
    const same = targets.filter((t) => t.name === target.name && t !== target);
    const links = await texts("[data-testid=check-peer] a");
    for (const other of same) if (!links.some((text) => text.startsWith(`Target ${two(other.target_id)} · `))) fail(here, "same name", `target ${other.target_id} has the same name and no link leads to it`);
    const scrolls = await evaluate("[...document.querySelectorAll('[data-testid=check-evidence] .chart-scroll')].filter((e) => e.checkVisibility() && e.scrollHeight > e.clientHeight + 2).length");
    holds("areas in the evidence that scroll up and down or are cut off", scrolls, 0);
    // Buttons and names can repeat, and a sentence says one thing once.
    const sentences = (await evaluate("document.querySelector('[data-testid=suite-pane]').innerText")).split(/\n|(?<=[.!?]) (?=[A-Z])/).map((s) => s.trim()).filter((s) => /^[A-Z].*[^.]\.$/.test(s) && s.split(" ").length > 3);
    for (const twice of new Set(sentences.filter((s, i) => sentences.indexOf(s) !== i))) fail(here, "once", `the page says twice: ${twice}`);
  }

  const stopped = targets.filter((t) => t.kind === "profile" && t.status === "error");
  for (const target of stopped) {
    step(`the stopped profile ${target.name}`);
    await load(route_to(target));
    const text = await evaluate("[...document.querySelectorAll('.suite-pane p, .suite-pane li, .suite-pane td')].filter((e) => e.checkVisibility() && !e.closest('[data-testid=check-advice], .check-commands')).map((e) => e.innerText).join('\\n')");
    const said = text.split(/\n|(?<=\.) /).filter((s) => /\b(no|none|not|nothing|never|before|without)\b/i.test(s) && /\b(costs?|measured?|measurements?|profiled|figures?)\b/i.test(s));
    if (said.length > 1) fail(here, "once", `the page says ${said.length} times that nothing was measured: ${said.join(" | ")}`);
  }

  const refuted = named("every byte is below 200", "solve");
  if (refuted) {
    step("the comparison that is false");
    await load(route_to(refuted));
    holds("comparison", await texts("[data-testid=proof-false]"), ["200 < 200 → False"]);
  }
  const race = named("two workers race", "model_explore");
  if (race) {
    step("the graph of a failure");
    await load(route_to(race));
    const order = await evaluate("(() => { const g = document.querySelector('.check-figure svg'); const l = document.querySelector('.model-trace'); return [!!g, !!l, !!g && !!l && !!(g.compareDocumentPosition(l) & Node.DOCUMENT_POSITION_FOLLOWING), g?.textContent.includes('breaks the rule')]; })()");
    holds("graph, steps, graph first, broken state", order, [true, true, true, true]);
  }

  step("links to targets");
  for (const [name, route, selector] of [["the overview", "suite", ".suite-times a[href*='#/'], .suite-gap-checks a[href*='#/']"], ["By module", "modules", ".suite-matrix-check"]]) {
    await send("Page.navigate", { url: "about:blank" });
    await send("Page.navigate", { url: server.url.replace("#/suite", `#/${route}`) });
    await until(`!!document.querySelector(${JSON.stringify(selector)})`);
    const links = await evaluate(`[...document.querySelectorAll(${JSON.stringify(selector)})].map((a) => [Number(a.hash.match(/\\/(\\d+)/)[1]), a.getAttribute("aria-label") ?? a.textContent, a.innerText])`);
    for (const [id, label, seen] of links) if (!label.startsWith(`Target ${two(id)} · `) || !/\([A-Z]/.test(label) || !seen.includes(two(id))) fail(`${here} in ${name}`, "number and kind", `"${label}" is read out and "${seen}" is shown for target ${id}`);
  }

  step("the theme");
  await load();
  for (const [theme, scheme] of [["Dark", "dark"], ["Light", "light"], ["System", "light dark"]]) {
    await evaluate(`(() => { const s = document.querySelector("[data-testid=suite-theme]"); s.selectedIndex = [...s.options].findIndex((o) => o.textContent === ${JSON.stringify(theme)}); s.dispatchEvent(new Event("change", { bubbles: true })); })()`);
    await settle();
    holds(`the colours of the browser's own parts with ${theme}`, await evaluate("getComputedStyle(document.documentElement).colorScheme"), scheme);
  }

  step("the focus after Reset filters");
  await evaluate("(() => { const s = document.querySelector('[data-testid=suite-outcome]'); s.selectedIndex = 1; s.dispatchEvent(new Event('change', { bubbles: true })); })()");
  await settle();
  await evaluate("document.querySelector('[data-testid=suite-reset]').focus()");
  await click("[data-testid=suite-reset]");
  holds("focus", await focused(), "suite-search");
  // The other button is in the list that a filter left empty.
  await evaluate("(() => { const f = document.querySelector('[data-testid=suite-search]'); f.focus(); f.select(); })()");
  await send("Input.insertText", { text: "no such target" });
  await settle();
  await evaluate("document.querySelector('[data-testid=suite-reset-empty]').focus()");
  await click("[data-testid=suite-reset-empty]");
  holds("focus after the button in the empty list", await focused(), "suite-search");

  step("the order and navigation on a phone");
  await look(phone);
  const clipped = await evaluate(`(() => {
    const select = document.querySelector("[data-testid=suite-order]");
    const natural = select.cloneNode(true);
    natural.style.cssText = "position:absolute; visibility:hidden; width:max-content";
    select.after(natural);
    const tooSmall = select.offsetWidth < natural.offsetWidth;
    natural.remove();
    const outside = [...document.querySelectorAll(".suite-views a, .suite-nav-button")].filter((e) => e.getBoundingClientRect().right > document.documentElement.clientWidth);
    return [...outside.map((e) => e.textContent), ...(tooSmall ? ["Order"] : [])];
  })()`);
  holds("clipped controls", clipped, []);
  await look(wide);

  step("the place in the list after Show list");
  await load();
  await evaluate("scrollTo(0, 40)");
  await settle();
  await click("[data-testid=suite-expand]");
  await click("[data-testid=suite-expand]");
  holds("scroll position", await evaluate("Math.round(scrollY)"), 40);

  // On each frame: where every heading, sentence and button of the target is,
  // from the first frame that shows it.
  const { identifier } = await send("Page.addScriptToEvaluateOnNewDocument", { source: `(() => {
    const first = new Map();
    window.__moved = [];
    const step = () => {
      for (const e of document.querySelectorAll(".suite-strip, [data-testid=suite-title], [data-testid=suite-pane], [data-testid=suite-pane] :is(h1, h2, h3, p, button, select, pre, table)")) {
        const r = e.getBoundingClientRect();
        if (!r.width || !r.height || !e.checkVisibility({ visibilityProperty: true })) continue;
        const place = [Math.round(r.left), Math.round(r.top + scrollY)];
        const was = first.get(e);
        if (!was) first.set(e, place);
        else if (Math.abs(was[0] - place[0]) > 1 || Math.abs(was[1] - place[1]) > 1) { __moved.push((e.dataset.testid ?? e.tagName + " " + e.textContent.slice(0, 30)) + " from " + was + " to " + place); first.set(e, place); }
      }
      window.__shown = first.size;
      requestAnimationFrame(step);
    };
    requestAnimationFrame(step);
  })()` });
  const kinds = [...new Set(targets.map((t) => views_of[t.kind]))].map((kind) => targets.find((t) => views_of[t.kind] === kind && t.status !== "error") ?? targets.find((t) => views_of[t.kind] === kind));
  for (const view of [wide, phone]) {
    await look(view);
    for (const target of kinds) {
      step(`a direct link to ${target.kind} "${target.name}" (${view.name})`);
      await load(route_to(target));
      await until("false", 400);
      const { moved, shown } = await evaluate("({ moved: __moved, shown: __shown })");
      if (!shown) fail(here, "stays in place", "nothing was watched");
      if (moved.length) fail(here, "stays in place", `${moved.length} parts moved after they were shown, such as ${moved[0]}`);
    }
  }
  await send("Page.removeScriptToEvaluateOnNewDocument", { identifier });

  // The reader points at the graph while using its controls, so its top stays on
  // each frame, and what they say about it stands below.
  const profile = targets.find((t) => t.kind === "profile" && t.status !== "error");
  for (const view of profile ? [wide, { ...wide, name: "narrow pane", width: 1000 }, phone] : []) {
    await look(view);
    await load(route_to(profile));
    const graph = ".flame-room svg";
    await until(`document.querySelectorAll("${graph} rect").length > 3`);
    await settle();
    // Chrome scrolls along with what moves in a scrolled page, which would hide it.
    await evaluate("document.head.insertAdjacentHTML('beforeend', '<style>* { overflow-anchor: none !important }</style>')");
    await evaluate(`document.querySelector("${graph}").scrollIntoView({ block: "start" }); document.querySelector(".suite-pane, body").scrollTop -= 200`);
    await settle();
    const press = (name) => evaluate(`(() => { const b = [...document.querySelectorAll(".suite-pane button")].find((b) => b.textContent.trim() === ${JSON.stringify(name)}); if (!b || b.disabled) return false; b.click(); return true; })()`);
    const search = (text) => evaluate(`(() => { const i = document.querySelector(".chart-search"); i.value = ${JSON.stringify(text)}; i.dispatchEvent(new Event("input", { bubbles: true })); return true; })()`);
    const zoom = async () => {
      const at = await evaluate(`(() => { const all = [...document.querySelectorAll("${graph} rect")].map((e) => e.getBoundingClientRect()); const w = Math.max(...all.map((r) => r.width)); const r = all.find((r) => r.width < w * 0.9 && r.width > 12 && r.top > 0 && r.bottom < innerHeight && document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2)?.closest("${graph}")); return r && { x: r.left + r.width / 2, y: r.top + r.height / 2 }; })()`);
      if (!at) return false;
      for (const type of ["mousePressed", "mouseReleased"]) await send("Input.dispatchMouseEvent", { type, ...at, button: "left", clickCount: 1 });
      return true;
    };
    const drawn = () => evaluate(`document.querySelector("${graph}").innerHTML`);
    for (const [name, act] of [
      ["Collapse library frames", () => press("Collapse library frames")], ["Collapse library frames, off", () => press("Collapse library frames")],
      ["Inverted", () => press("Inverted")], ["Inverted, off", () => press("Inverted")],
      ["Trim outer harness, off", () => press("Trim outer harness")], ["Trim outer harness", () => press("Trim outer harness")],
      ["a search", () => search("tidy")], ["a cleared search", () => search("")],
      ["a zoom", zoom], ["Back to the whole stack", () => press("Back to the whole stack")],
    ]) {
      step(`the stack graph through ${name} (${view.name})`);
      const before = await drawn();
      await evaluate(`(() => { const top = () => Math.round(document.querySelector("${graph}").getBoundingClientRect().top); const run = window.__tops = [top()]; const step = () => { if (window.__tops !== run) return; run.push(top()); requestAnimationFrame(step); }; requestAnimationFrame(step); })()`);
      if (!(await act())) { fail(here, "control", "it is not there or cannot be used"); continue; }
      await settle();
      await until("false", 150);
      if ((await drawn()) === before) fail(here, "control", "the graph is as it was");
      const tops = await evaluate("[Math.min(...__tops), Math.max(...__tops)]");
      if (tops[1] - tops[0] > 1) fail(here, "stays in place", `the top of the graph moved between ${tops[0]} and ${tops[1]} px`);
    }
  }

  // How strong a tint is depends on what was measured. At its strongest, 40%,
  // the text on it must be readable in both themes.
  for (const view of views) {
    step(`the tints of a stack graph (${view.name})`);
    await look(view);
    const weak = await evaluate(`(() => {
      const box = document.createElement("i");
      document.querySelector(".flame-room").append(box);
      const read = (colour) => { box.style.color = colour; const [r, g, b] = getComputedStyle(box).color.match(/[\\d.]+/g).map(Number); return getComputedStyle(box).color.startsWith("color(") ? [r, g, b] : [r / 255, g / 255, b / 255]; };
      const light = (colour) => { const [r, g, b] = read(colour).map((v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4)); return 0.2126 * r + 0.7152 * g + 0.0722 * b; };
      const ink = light("var(--ink)");
      const found = ["--c0", "--c1", "--c2", "--warnc", "--bad", "--muted"].filter((hue) => { const under = light("color-mix(in srgb, var(" + hue + ") 40%, var(--surface, var(--panel)))"); return (Math.max(ink, under) + 0.05) / (Math.min(ink, under) + 0.05) < 4.5; });
      box.remove();
      return found.join();
    })()`);
    holds("colours too strong for text", weak, "");
  }

  step("What to do next on a phone");
  await look(phone);
  await load(route_to(targets.find((t) => t.status === "finding") ?? targets[0]));
  await click(".check-jump");
  holds("focus", await focused(), "check-next");
  await look(wide);
}
