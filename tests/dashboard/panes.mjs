// What the page of a target says and leads to: what to do about a failure, the
// evidence for it, the links to other targets, and where the focus and the
// list are after a button. browser.mjs runs this. It takes about 25 seconds:
// it opens each target that failed or stopped.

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
  for (const target of targets.filter((t) => ["finding", "error"].includes(t.status))) {
    step(`what to do about ${target.name}`);
    await load(route_to(target));
    const advice = await evaluate("(() => { const a = document.querySelector('[data-testid=check-advice]'); const c = document.querySelector('.check-commands'); return a && [a.textContent.trim(), !c || !!(a.compareDocumentPosition(c) & Node.DOCUMENT_POSITION_FOLLOWING)]; })()");
    if (!advice?.[0]) fail(here, "advice", "the page offers a command and does not say what to look at or decide");
    else if (!advice[1]) fail(here, "advice", "the command comes before the advice");
    const same = targets.filter((t) => t.name === target.name && t !== target);
    const links = await texts("[data-testid=check-peer] a");
    for (const other of same) if (!links.some((text) => text.startsWith(`Target ${two(other.target_id)} · `))) fail(here, "same name", `target ${other.target_id} has the same name and no link leads to it`);
    const scrolls = await evaluate("[...document.querySelectorAll('[data-testid=check-evidence] .chart-scroll')].filter((e) => e.scrollHeight > e.clientHeight + 2 && getComputedStyle(e).overflowY !== 'hidden').length");
    holds("areas in the evidence that scroll up and down", scrolls, 0);
  }

  const stopped = targets.filter((t) => t.kind === "profile" && t.status === "error");
  for (const target of stopped) {
    step(`the stopped profile ${target.name}`);
    await load(route_to(target));
    const said = (await evaluate("document.querySelector('.suite-pane').innerText")).match(/recorded any costs|nothing was measured|No costs/gi) ?? [];
    if (said.length > 1) fail(here, "once", `the page says ${said.length} times that nothing was measured`);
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

  step("the place in the list after Show list");
  await load();
  await evaluate("scrollTo(0, 40)");
  await settle();
  await click("[data-testid=suite-expand]");
  await click("[data-testid=suite-expand]");
  holds("scroll position", await evaluate("Math.round(scrollY)"), 40);

  step("What to do next on a phone");
  await look(phone);
  await load(route_to(targets.find((t) => t.status === "finding") ?? targets[0]));
  await click(".check-jump");
  holds("focus", await focused(), "check-next");
  await look(wide);
}
