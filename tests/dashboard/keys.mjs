// The way of a keyboard through the report: from a row to its evidence and
// back, the names above the strip, the tabs, and what stays in sight on the
// way. browser.mjs runs this. It takes about 60 seconds: it goes to every kind
// of target, at two widths.

const codes = { Tab: 9, Enter: 13, Escape: 27, End: 35, Home: 36, ArrowLeft: 37, ArrowRight: 39 };

export async function check_keys({ server, targets, page, look, until, settle, fail, route_of, views, at }) {
  const { send, evaluate } = page;
  const [wide, phone] = [views[0], views.find((v) => v.width < 500)];
  let here = "";
  const step = (name) => { here = name; at(name); };
  const holds = (what, found, expected) => { if (JSON.stringify(found) !== JSON.stringify(expected)) fail(here, what, `${JSON.stringify(found)}, not ${JSON.stringify(expected)}`); };
  const press = async (key, modifiers = 0) => {
    const event = { key, code: key, windowsVirtualKeyCode: codes[key], modifiers, ...(key === "Enter" ? { text: "\r" } : {}) };
    for (const type of ["keyDown", "keyUp"]) await send("Input.dispatchKeyEvent", { type, ...event });
    await settle();
  };
  const load = async (target) => {
    await send("Page.navigate", { url: "about:blank" });
    await send("Page.navigate", { url: target ? server.url.replace("#/suite", `#/${route_of[target.kind]}/${target.target_id}`) : server.url });
    await until(`!!document.querySelector('${target ? "[data-testid=check-next]" : "[data-testid=suite-target]"}')`);
    await settle();
  };
  const choose = async (id, value) => {
    await evaluate(`(() => { const s = document.querySelector("[data-testid=${id}]"); s.selectedIndex = [...s.options].findIndex((o) => o.textContent.split(" (")[0] === ${JSON.stringify(value)}); s.dispatchEvent(new Event("change", { bubbles: true })); })()`);
    await settle();
  };
  const number = () => evaluate("Number(document.querySelector('[data-testid=suite-target-number]')?.textContent.match(/\\d+/)?.[0] ?? 0)");
  const mode = () => evaluate("document.querySelector('main').className.match(/in-(\\w+)/)[1]");
  // What has the focus, and whether a reader can see that it has.
  const focused = () => evaluate("(() => { const e = document.activeElement, r = e.getBoundingClientRect(), s = getComputedStyle(e); return { id: e.dataset.testid ?? e.id ?? e.tagName, seen: r.width > 20 && r.height > 16 && r.bottom > 0 && r.top < innerHeight && s.outlineStyle !== 'none' && parseFloat(s.outlineWidth) >= 1 }; })()");
  const at_focus = async (what, id) => holds(what, await focused(), { id, seen: true });
  const rows = () => evaluate("[...document.querySelectorAll('[data-testid=suite-target]')].map((e) => Number(e.querySelector('.suite-number').textContent.match(/\\d+/)[0]))");
  const row_in_focus = () => evaluate("Number(document.activeElement.closest('[data-testid=suite-target]')?.querySelector('.suite-number').textContent.match(/\\d+/)[0] ?? 0)");
  const views_of = (kind) => route_of[kind];
  const kinds = [...new Set(targets.map((t) => views_of(t.kind)))].map((kind) => targets.find((t) => views_of(t.kind) === kind && t.status !== "error") ?? targets.find((t) => views_of(t.kind) === kind));

  await look(wide);
  for (const [order, result] of [["Target number", ""], ["Needs attention first", "Needs attention"]]) {
    await load();
    await choose("suite-order", order);
    if (result) await choose("suite-outcome", result);
    const list = await rows();
    const visited = result ? [list[0], list.at(-1)] : [...new Set([list[0], ...kinds.map((t) => t.target_id), list.at(-1)])];
    for (const id of visited) {
      step(`from row ${id} to its evidence and back (${order})`);
      await evaluate(`document.querySelector('[data-testid=suite-target][href*="/${id}?"]').focus()`);
      await press("Enter");
      holds("the row keeps the focus", [await row_in_focus(), await number()], [id, id]);
      await press("Tab");
      await at_focus("one Tab further", "leap-evidence");
      await press("Enter");
      await at_focus("the evidence", "check-evidence");
      if (!(await evaluate("document.activeElement.getAttribute('aria-label')"))) fail(here, "name", "the evidence has no name");
      await press("Tab", 8);
      await at_focus("one Shift+Tab back", "leap-list");
      await press("Enter");
      holds("the same row, list and target", [await row_in_focus(), await rows(), await number()], [id, list, id]);
    }
  }
  step("from the strip to the evidence");
  await load();
  await evaluate("document.querySelector('.suite-mark[tabindex=\"0\"]').focus()");
  await press("End");
  await press("Enter");
  await press("Tab");
  await at_focus("one Tab further", "leap-evidence");
  await press("Enter");
  await at_focus("the evidence", "check-evidence");

  for (const view of [wide, phone]) {
    await look(view);
    for (const [arrow, from] of [["pager-previous", targets[1]], ["pager-next", targets.at(-2)]]) {
      step(`${arrow} to the end of the list (${view.name})`);
      await load(from);
      await evaluate(`document.querySelector("[data-testid=${arrow}]").focus()`);
      await press("Enter");
      await at_focus("the target takes the focus", "suite-pane");
    }
  }

  // The name of a mark leaves the arrows and the way back in use.
  const over = () => evaluate(`(() => {
    const tip = document.querySelector("[data-testid=suite-tip]");
    if (!tip) return "no name is shown";
    const t = tip.getBoundingClientRect();
    if (t.left < -1 || t.right > innerWidth + 1) return "the name leaves the window";
    const under = [...document.querySelectorAll("[data-testid=suite-back], [data-testid=suite-target-number], [data-testid=suite-expand], .suite-pager > *, .suite-mark")].filter((e) => { const r = e.getBoundingClientRect(); return e.checkVisibility() && r.left < t.right && r.right > t.left && r.top < t.bottom && r.bottom > t.top; });
    return under.map((e) => e.dataset.testid).join();
  })()`);
  const tip = () => evaluate("document.querySelector('[data-testid=suite-tip]')?.textContent ?? ''");
  for (const [view, expand] of [[wide, false], [wide, true], [phone, false], [{ ...phone, name: "small phone", width: 320 }, false]]) {
    await look(view);
    await load(targets[1]);
    if (expand) { await evaluate("document.querySelector('[data-testid=suite-expand]').click()"); await settle(); }
    const was = await mode();
    step(`the name of a mark (${view.name}, ${was})`);
    await evaluate("document.querySelector('.suite-mark[tabindex=\"0\"]').focus()");
    await press("Home");
    for (const target of targets) {
      const covered = await over();
      if (covered) { fail(here, "covers", `the name of "${target.name}": ${covered}`); break; }
      if (target !== targets.at(-1)) await press("ArrowRight");
    }
    await press("Home");
    await press("ArrowRight");
    await press("ArrowRight");
    const on = () => evaluate("Number(document.activeElement.closest('.suite-mark')?.textContent ?? 0)");
    const third = targets[2];
    holds("before Escape", [await on(), (await tip()).includes(third.name)], [third.target_id, true]);
    await press("Escape");
    holds("Escape takes the name away, and nothing else", [await tip(), await on(), await mode(), await number()], ["", third.target_id, was, targets[1].target_id]);
    await press("ArrowRight");
    await press("ArrowLeft");
    holds("the next key shows a name again", (await tip()).includes(third.name), true);
    await press("Enter");
    holds("Enter", [await number(), await mode()], [third.target_id, was]);
  }
  step("a second Escape leaves the full view");
  await look(wide);
  await load(targets[1]);
  await evaluate("document.querySelector('[data-testid=suite-expand]').click()");
  await settle();
  await evaluate("document.querySelector('.suite-mark[tabindex=\"0\"]').focus()");
  await press("ArrowRight");
  await press("Escape");
  await press("Escape");
  holds("mode", await mode(), "split");

  // What a tab opens is in sight, below the strip, wherever the tab was.
  for (const view of [wide, phone]) {
    await look(view);
    for (const target of kinds) {
      step(`the tabs of ${target.kind} "${target.name}" (${view.name})`);
      await load(target);
      const groups = await evaluate("document.querySelectorAll('.suite-pane .tabs').length");
      for (let g = 0; g < groups; g++) {
        const names = await evaluate(`[...document.querySelectorAll('.suite-pane .tabs')[${g}]?.querySelectorAll('.tab') ?? []].map((e) => e.textContent)`);
        for (const [i, name] of names.entries()) {
          await evaluate(`(() => { const t = document.querySelectorAll('.suite-pane .tabs')[${g}]; t.scrollIntoView({ block: "end" }); const b = t.querySelectorAll('.tab')[${i}]; b.focus({ preventScroll: true }); b.click(); })()`);
          await settle();
          const seen = await evaluate(`(() => {
            const t = document.querySelectorAll('.suite-pane .tabs')[${g}], b = t.querySelectorAll('.tab')[${i}], r = t.getBoundingClientRect();
            const pane = document.querySelector('.suite-pane').getBoundingClientRect(), strip = document.querySelector('.suite-strip').getBoundingClientRect();
            const panel = (t.closest('.bench-lens-bar') ?? t.closest('.check-details > div') ?? t).nextElementSibling;
            // The first line of it, or all of it when it is shorter.
            const end = Math.min(panel.getBoundingClientRect().bottom, panel.getBoundingClientRect().top + 40);
            const c = document.getElementById(b.getAttribute("aria-controls"));
            return { below: r.top >= strip.bottom - 1, line: end <= Math.min(innerHeight, ${view === wide} ? pane.bottom : innerHeight) + 1, focus: document.activeElement === b, linked: b.getAttribute("role") !== "tab" || (c?.getAttribute("role") === "tabpanel" && c.getAttribute("aria-labelledby") === b.id) };
          })()`);
          holds(`"${name}"`, seen, { below: true, line: true, focus: true, linked: true });
        }
      }
      if (await evaluate("(() => { const t = document.querySelector('.check-details [role=tab][aria-selected=true]'); t?.focus(); return !!t; })()")) {
        await press("Tab");
        holds("Tab goes into the panel", await evaluate("document.activeElement.getAttribute('role')"), "tabpanel");
      }
    }
  }

  // The end of a target can be reached without a move of the page.
  for (const view of [wide, { ...wide, name: "small desktop", width: 1024, height: 768 }]) {
    await look(view);
    for (const target of kinds) for (const down of [0, 90, 600]) {
      step(`the height of ${target.kind} "${target.name}" (${view.name}, ${down} px down)`);
      await load(target);
      await evaluate(`scrollTo(0, ${down})`);
      await settle();
      const [end, height] = await evaluate("[Math.round(document.querySelector('.suite-pane').getBoundingClientRect().bottom), innerHeight]");
      if (end > height + 1) fail(here, "height", `it ends at ${end} px of ${height}`);
    }
  }

  // Colour aside, a mark says whether a target has no result or has limits.
  for (const view of views.slice(0, 2)) {
    step(`the marks without colour (${view.name})`);
    await look(view);
    await load();
    const shapes = await evaluate(`Object.fromEntries(["is-unclear", "is-partial", "is-nothing", "is-stopped", "is-failed", "is-passed", "is-measured"].flatMap((name) => {
      const e = document.querySelector(".suite-mark." + name + " > i");
      if (!e) return [];
      const s = getComputedStyle(e);
      return [[name, [s.height, s.clipPath, s.borderTopStyle, s.borderTopWidth, s.backgroundImage.includes("gradient"), s.backgroundColor === "rgba(0, 0, 0, 0)"].join()]];
    }))`);
    for (const [name, shape] of Object.entries(shapes)) for (const [other, same] of Object.entries(shapes)) if (name < other && shape === same) fail(here, "shape", `${name} and ${other} differ by colour alone`);
    if (!shapes["is-unclear"] || !shapes["is-partial"]) fail(here, "shape", "the recording has no such targets");
  }

  // The jump on a phone stands only for what is out of sight.
  await look(phone);
  for (const target of targets) {
    step(`the jump on the phone of ${target.kind} "${target.name}"`);
    await load(target);
    const [shown, near] = await evaluate("(() => { const next = document.querySelector('[data-testid=check-next]'); const lead = [...next.children].slice(1).find((e) => e.getBoundingClientRect().height > 0) ?? next; return [document.querySelector('.check-jump').checkVisibility(), lead.getBoundingClientRect().bottom + scrollY <= innerHeight]; })()");
    if (shown === near) fail(here, "jump", near ? "what to do next is in sight, and the jump to it too" : "what to do next is out of sight, without a jump to it");
  }

  step("the summary for a bug report");
  for (const target of targets.filter((t) => t.kind === "solve" && t.status === "finding")) {
    await load(target);
    await evaluate("document.querySelector('[data-testid=check-share] summary').click()");
    await settle();
    const text = await evaluate("document.querySelector('[data-testid=check-share]').innerText");
    if (!text.includes(`Target: ${target.name}`)) fail(here, "preview", "it does not show the text that is copied");
    if (/\b\w+ = -?\d/.test(text) || text.includes("token=")) fail(here, "private", `it holds an input or the token: ${text}`);
  }
  await look(wide);
}
