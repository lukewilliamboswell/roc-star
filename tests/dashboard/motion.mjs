// What a reader sees between two pages. browser.mjs runs this.
//
// A page can be right when it is still, and jump, flash or lose its navigation
// on the way there. So each animation frame of a move is recorded, and the
// positions in one frame are compared with those in the next. No pictures are
// compared.
import { sleep } from "../../report/dev/chrome.mjs";

/** Runs in the page: note the positions on every animation frame. */
const recorder = `(() => {
  if (window.__motion) return;
  const seen = (e) => !!e && e.checkVisibility({ visibilityProperty: true, opacityProperty: true });
  const find = (selector) => document.querySelector(selector);
  const box = (e) => { const r = e.getBoundingClientRect(); return [r.left, r.top + scrollY, r.width].map((n) => Math.round(n * 10) / 10); };
  // Beside the list the target scrolls by itself, so its parts are placed in it.
  const placed = (e, pane) => { const r = e.getBoundingClientRect(), p = pane.getBoundingClientRect(); return [r.left - p.left, r.top - p.top + pane.scrollTop, r.width].map((n) => Math.round(n * 10) / 10); };
  const motion = window.__motion = { frames: [], on: false, start: 0 };
  const step = (now) => {
    if (motion.on) {
      const main = find("main"), pane = find("[data-testid=suite-pane]"), next = find(".suite-pager [data-testid=pager-next]") ?? find(".suite-pager > :last-child");
      const parts = {};
      for (const id of ["suite-target-title", "check-sentence", "check-evidence", "check-next", "check-unchecked", "check-details"]) { const e = find("[data-testid=" + id + "]"); if (pane && seen(e)) parts[id] = placed(e, pane); }
      parts.blocks = [...(pane?.querySelectorAll("h2, h3, table, svg, pre, select, [role=tab]") ?? [])].filter(seen).map((e) => [e.tagName, ...placed(e, pane)].join(" "));
      const evidence = find("[data-testid=check-evidence]");
      motion.frames.push({
        at: Math.round(now - motion.start), y: Math.round(scrollY), width: Math.round(document.body.getBoundingClientRect().width), height: pane?.scrollHeight ?? 0, down: pane?.scrollTop ?? 0,
        nav: seen(find(".suite-strip")), bar: seen(find(".suite-strip")) ? box(find(".suite-strip")).concat(find(".suite-strip").offsetHeight) : null,
        next: seen(next) ? box(next)[0] : null, position: find("[data-testid=suite-target-number]")?.textContent ?? "",
        title: seen(find("[data-testid=suite-target-title]")) ? find("[data-testid=suite-target-title]").textContent : "",
        content: seen(evidence) && evidence.innerText.trim() !== "", waiting: !!find("[data-testid=suite-waiting]") || /Loading/.test(pane?.innerText ?? ""),
        said: find("[data-testid=suite-waiting]") ? seen(find("[data-testid=suite-waiting] p")) : /Loading/.test(pane?.innerText ?? ""),
        problem: seen(find("[data-testid=suite-problem]")), empty: !pane || pane.innerText.trim() === "", parts,
      });
    }
    requestAnimationFrame(step);
  };
  requestAnimationFrame(step);
})()`;

export async function check_motion({ server, targets, page, look, until, settle, requests, fail, route_of, at }) {
  const { send, evaluate, on } = page;
  const label = (t) => `${t.kind} "${t.name}"`;
  const address = (t) => `#/${route_of[t.kind]}/${t.target_id}?token=${server.token}`;
  const next = "document.querySelector('.suite-pager [data-testid=pager-next]')";
  const number = (t) => `Target ${String(t.target_id).padStart(2, "0")}`;
  const quiet = async () => { await settle(); await sleep(120); };
  const record = () => evaluate("(__motion.frames = [], __motion.start = performance.now(), __motion.on = true)");
  const recorded = () => evaluate("(__motion.on = false, __motion.frames)");
  const load = async (hash) => {
    await send("Page.navigate", { url: "about:blank" });
    await send("Page.navigate", { url: `${new URL(server.url).origin}/${hash}` });
    await until("!!document.querySelector('nav')");
    await settle();
    await evaluate(recorder);
  };
  const press = async (key, code) => {
    await send("Input.dispatchKeyEvent", { type: "keyDown", key, code: key, windowsVirtualKeyCode: code, ...(key === "Enter" ? { text: "\r" } : {}) });
    await send("Input.dispatchKeyEvent", { type: "keyUp", key, code: key, windowsVirtualKeyCode: code });
  };
  const click = async (x, y) => { for (const type of ["mousePressed", "mouseReleased"]) await send("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 }); };
  // What the reader has open, besides the text.
  const state = "[document.querySelector('[data-testid=suite-pane]').innerText.replace(/\\s+/g, ' '), ...[...document.querySelector('[data-testid=suite-pane]').querySelectorAll('[aria-pressed], [aria-selected], .tab, select, input, details')].map((e) => [e.className, e.getAttribute('aria-pressed'), e.getAttribute('aria-selected'), e.value, e.open].join())].join('\\n')";
  // Open, sort and choose things that belong to this check alone.
  const disturb = `(async () => {
    const pause = () => new Promise((done) => setTimeout(done, 30));
    const each = (selector) => [...document.querySelectorAll("[data-testid=suite-pane] " + selector)].filter((e) => e.checkVisibility() && !e.disabled);
    for (const group of [".tabs", "[role=tablist]", ".bench-segment"]) for (const strip of each(group)) { const buttons = strip.querySelectorAll("button"); if (buttons.length > 1 && !strip.closest(".check-shell") && !strip.classList.contains("check-shell")) { buttons[buttons.length - 1].click(); await pause(); } }
    for (const choice of each("select")) if (choice.options.length > 1) { choice.selectedIndex = choice.options.length - 1; choice.dispatchEvent(new Event("change", { bubbles: true })); await pause(); }
    for (const sort of each("th button").slice(0, 1)) { sort.click(); await pause(); }
    for (const copy of each("button").filter((b) => /^Copy/.test(b.getAttribute("aria-label") ?? b.textContent)).slice(0, 1)) { copy.click(); await pause(); }
    for (const more of each("details")) more.open = true;
  })()`;

  /** Every rule about one move from a check to another. */
  const judge = (frames, from, to, { wait, narrow = false }) => {
    const where = `${label(from)} to ${label(to)}`;
    const said = new Set();
    const wrong = (rule, detail) => { if (!said.has(rule)) { said.add(rule); fail(where, rule, detail); } };
    const start = frames[0];
    let shown = null;
    for (const f of frames) {
      if (!f.nav) wrong("navigation gone", `no strip of targets ${f.at} ms after the click`);
      if (f.next === null) wrong("navigation gone", `no pager ${f.at} ms after the click`);
      else if (f.next !== start.next) wrong("pager moved", `Next is at x ${f.next} after ${start.next}`);
      if (f.nav && f.bar[3] !== start.bar[3]) wrong("strip changed height", `${f.bar[3]} px after ${start.bar[3]}`);
      if (f.width !== start.width) wrong("content width changed", `${f.width} px after ${start.width}, ${f.at} ms after the click`);
      if (f.empty) wrong("empty page", `nothing below the top bar ${f.at} ms after the click`);
      if (f.said && f.at < 250) wrong("loading flashed", `a loading text ${f.at} ms after the click`);
      if (f.waiting && !wait) wrong("waited", `the content was not ready ${f.at} ms after the click`);
      if (f.title && f.title === from.name && f.position === number(to) && from.name !== to.name) wrong("two checks at once", `the page of ${label(from)} below the position of the next check`);
      if (f.title === to.name && f.content && f.position === number(to)) {
        shown ??= f;
        for (const [id, place] of Object.entries(f.parts)) if (id === "blocks") {
          // A chart is drawn once its frame is measured, in room that is already
          // held. So a block may appear, but none that was shown may move or go.
          const moved = shown.parts.blocks.filter((b) => !place.includes(b));
          if (moved.length) wrong("moved after it was shown", `${moved.length} of ${shown.parts.blocks.length} blocks are no longer where they were, such as "${moved[0]}", ${f.at - shown.at} ms later`);
        } else if (JSON.stringify(place) !== JSON.stringify(shown.parts[id])) wrong("moved after it was shown", `${id} went from ${shown.parts[id]} to ${place}, ${f.at - shown.at} ms later`);
        if (f.height !== shown.height) wrong("moved after it was shown", `the page went from ${shown.height} to ${f.height} px high, ${f.at - shown.at} ms later`);
      }
    }
    if (!shown) wrong("never shown", "the next check did not appear");
    else if (frames.at(-1).down !== 0 || (narrow && frames.at(-1).y !== 0)) wrong("scroll", `the new check starts ${frames.at(-1).down || frames.at(-1).y} px down`);
  };

  // Every check as it is when it is opened by itself.
  const view = { name: "motion", width: 1400, height: 1000, theme: "light" };
  await look(view);
  const alone = [];
  for (const target of targets) { at(label(target)); await load(address(target)); await quiet(); alone.push(await evaluate(state)); }

  // Page through all of them, from the keyboard, then with a still pointer.
  const kept = { moves: 0, preloaded: 0 };
  for (const [size, how] of [[view, "keyboard"], [{ ...view, width: 390, height: 844 }, "pointer"]]) {
    await look(size);
    at(label(targets[0]));
    await load(address(targets[0]));
    await quiet();
    const spot = await evaluate(`(() => { const r = ${next}.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()`);
    if (how === "keyboard") await evaluate(`${next}.focus()`);
    for (let i = 1; i < targets.length; i++) {
      const [from, to] = [targets[i - 1], targets[i]];
      const where = `${label(from)} to ${label(to)}`;
      at(where);
      if (how === "keyboard") { await evaluate(disturb); await settle(); await evaluate(`${next}.focus({ preventScroll: true })`); }
      await evaluate(`for (const e of document.querySelectorAll(".suite-navigation, .suite-strip, .suite-pager, .suite-pager > *")) e.__kept = true; { const e = document.querySelector("[data-testid=check-evidence]"); if (e) e.__of = ${JSON.stringify(route_of[from.kind])}; }`);
      await evaluate("scrollTo(0, 200); document.querySelector('[data-testid=suite-pane]').scrollTop = 200");
      await sleep(40);
      const before = requests.length;
      await record();
      await sleep(40);
      if (how === "keyboard") await press("Enter", 13); else { await evaluate("scrollTo(0, 0)"); await sleep(20); await click(...spot); }
      await until(`document.querySelector("[data-testid=suite-target-number]")?.textContent === "${number(to)}"`, 3000);
      await quiet();
      const frames = await recorded();
      judge(frames, from, to, { wait: false, narrow: how === "pointer" });
      const own = `/api/${route_of[to.kind]}/${to.target_id}`;
      const asked = requests.slice(before);
      if (asked.includes(own) || asked.includes("/api/suite")) fail(where, "asked again", `the click requested ${asked.filter((p) => p === own || p === "/api/suite")}`);
      else kept.preloaded++;
      kept.moves++;
      if (!await evaluate(`[...document.querySelectorAll(".suite-navigation, .suite-strip, .suite-pager, .suite-pager > *")].every((e) => e.__kept)`)) fail(where, "built again", "the top bar is not the same elements as before");
      if (route_of[from.kind] === route_of[to.kind] && !await evaluate(`document.querySelector("[data-testid=check-evidence]")?.__of === ${JSON.stringify(route_of[to.kind])}`)) fail(where, "built again", "the view was built again for a check of the same kind");
      if (how === "keyboard") {
        const last = i === targets.length - 1;
        if (!await evaluate(last ? "document.activeElement === document.querySelector('[data-testid=suite-pane]')" : `document.activeElement === ${next}`)) fail(where, "focus", `focus is on ${await evaluate("document.activeElement.outerHTML.slice(0, 80)")}`);
        // Commands and tables are compared with the reader's own shell kept.
        const now = await evaluate(state);
        if (now !== alone[i]) { const [a, b] = [now.split("\n"), alone[i].split("\n")]; const k = a.findIndex((line, n) => line !== b[n]); const c = [...(a[k] ?? "")].findIndex((ch, n) => ch !== (b[k] ?? "")[n]); fail(where, "left behind", `it differs from the same check opened by itself: "${(a[k] ?? "").slice(Math.max(0, c - 30), c + 50)}", not "${(b[k] ?? "").slice(Math.max(0, c - 30), c + 50)}"`); }
      }
    }
  }

  // Back returns to the place the reader left.
  await look({ ...view, width: 390, height: 844 });
  const long = targets.findIndex((t, i) => t.kind === "fuzz" && i + 1 < targets.length);
  at(`Back to ${label(targets[long])}`);
  await load(address(targets[long]));
  await quiet();
  await evaluate("scrollTo(0, 150)");
  await sleep(50);
  const place = await evaluate("Math.round(scrollY)");
  await evaluate(`${next}.click()`);
  await quiet();
  await evaluate("history.back()");
  await until(`document.querySelector("[data-testid=suite-target-title]")?.textContent === ${JSON.stringify(targets[long].name)}`);
  await quiet();
  const back = await evaluate("Math.round(scrollY)");
  if (place === 0) fail(label(targets[long]), "scroll", "the page is too short to test Back");
  if (back !== place) fail(label(targets[long]), "scroll", `Back returns to ${back} px, and the reader left at ${place}`);

  // A slow answer: the new check's name at once, never the old check's content.
  let hold = "";
  // A handler cannot be taken off again, so it stops answering.
  let slowly = true;
  on("Fetch.requestPaused", async (m) => {
    if (!slowly) return;
    if (hold && m.request.url.includes(hold)) await sleep(900);
    await send("Fetch.continueRequest", { requestId: m.requestId }).catch(() => {});
  });
  const slow = targets.length - 1;
  await look(view);
  at(`slow answer for ${label(targets[slow])}`);
  await load(address(targets[0]));
  await quiet();
  hold = `/api/${route_of[targets[slow].kind]}/${targets[slow].target_id}`;
  await send("Fetch.enable", { patterns: [{ urlPattern: "*/api/*", requestStage: "Request" }] });
  await record();
  await sleep(30);
  await evaluate(`location.hash = ${JSON.stringify(address(targets[slow]))}`);
  await until(`document.querySelector("[data-testid=check-evidence]") && document.querySelector("[data-testid=suite-target-title]")?.textContent === ${JSON.stringify(targets[slow].name)}`, 5000);
  await quiet();
  const frames = await recorded();
  judge(frames, targets[0], targets[slow], { wait: true });
  const named = frames.find((f) => f.title === targets[slow].name)?.at;
  if (named === undefined || named > 250) fail(label(targets[slow]), "slow answer", `its name is shown after ${named} ms`);
  if (!frames.some((f) => f.said && f.at > 300)) fail(label(targets[slow]), "slow answer", "the page never says that it is loading");
  if (frames.some((f) => f.title === targets[slow].name && f.content && f.at < 850)) fail(label(targets[slow]), "slow answer", "content is shown before the answer came");
  slowly = false;
  await send("Fetch.disable");
  return kept;
}

/** The overview: its tabs and filters keep their places, and a running suite
    does not move the rows a reader is about to click. */
export async function check_overview_motion({ server, page, look, until, settle, fail, at }) {
  const { send, evaluate, on } = page;
  at("overview tabs");
  await look({ name: "motion", width: 1400, height: 1000, theme: "light" });
  await send("Page.navigate", { url: "about:blank" });
  await send("Page.navigate", { url: server.url });
  await until("!!document.querySelector('[data-testid=suite-target]')");
  await settle();
  const places = "JSON.stringify([...document.querySelectorAll('.suite-navigation, .suite-view-link')].map((e) => { const r = e.getBoundingClientRect(); return [Math.round(r.left), Math.round(r.top + scrollY), Math.round(r.width)]; }))";
  const start = await evaluate(places);
  for (const name of ["By module", "Query with SQL", "Targets"]) {
    await evaluate(`[...document.querySelectorAll(".suite-view-link")].find((e) => e.textContent === ${JSON.stringify(name)}).click()`);
    await settle();
    const now = await evaluate(places);
    if (now !== start) fail(`overview > ${name}`, "tabs moved", `${now}, not ${start}`);
  }
  const tools = "JSON.stringify([...document.querySelectorAll('.suite-check-tools > *:not([data-testid=suite-reset]), .suite-outcomes button, .suite-mark')].map((e) => { const r = e.getBoundingClientRect(); return [Math.round(r.left), Math.round(r.top + scrollY), Math.round(r.width)]; }))";
  const still = await evaluate(tools);
  for (const index of [1, 2]) {
    await evaluate(`document.querySelectorAll(".suite-outcomes button")[${index}].click()`);
    await settle();
    const now = await evaluate(tools);
    if (now !== still) fail("overview > filters", "filters moved", `${now}, not ${still}`);
  }

  // The same recording, as if its checks were ending one after another.
  let turn = 0;
  let live = true;
  on("Fetch.requestPaused", async (m) => {
    if (!live) return;
    if (m.responseStatusCode !== 200) return send("Fetch.continueRequest", { requestId: m.requestId }).catch(() => {});
    const { body, base64Encoded } = await send("Fetch.getResponseBody", { requestId: m.requestId });
    const answer = JSON.parse(base64Encoded ? Buffer.from(body, "base64").toString() : body);
    if (answer.targets) {
      const done = 2 + 3 * turn++;
      answer.run_meta[0].status = "running";
      if (answer.report_file?.[0]) answer.report_file[0].writer_gone = 0;
      answer.targets = answer.targets.map((t, i) => (i < done ? t : { ...t, status: i === done ? "running" : "pending", failure_reason: null, summary_line: null, duration_ms: null, trust_level: "full" }));
    }
    await send("Fetch.fulfillRequest", { requestId: m.requestId, responseCode: 200, responseHeaders: [{ name: "content-type", value: "application/json" }], body: Buffer.from(JSON.stringify(answer)).toString("base64") });
  });
  at("a running suite");
  await send("Fetch.enable", { patterns: [{ urlPattern: "*/api/suite", requestStage: "Response" }] });
  await send("Page.navigate", { url: "about:blank" });
  await send("Page.navigate", { url: server.url });
  await until("!!document.querySelector('[data-testid=suite-target]')");
  await sleep(200);
  const rows = "Object.fromEntries([...document.querySelectorAll('[data-testid=suite-target]')].map((e) => [e.querySelector('.suite-target-name').textContent + e.getAttribute('href').split('?')[0], Math.round(e.getBoundingClientRect().top + scrollY)]))";
  const first = await evaluate(rows);
  const seen = turn;
  await until("false", 6500);
  const later = await evaluate(rows);
  if (turn < seen + 2) fail("a running suite", "live updates", `the overview asked ${turn - seen} times in 6.5 s`);
  const moved = Object.keys(first).filter((name) => first[name] !== later[name]);
  if (moved.length) fail("a running suite", "rows moved", `${moved.length} of ${Object.keys(first).length} rows moved, such as ${moved[0]} from ${first[moved[0]]} to ${later[moved[0]]}`);
  live = false;
  await send("Fetch.disable");
  // The report keeps the list of the run, so what follows needs a new start.
  await send("Page.navigate", { url: "about:blank" });
}
