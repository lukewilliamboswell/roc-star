// The list, the strip and the target beside them: what the outcomes and the
// filters leave, where the keys lead, and the way there and back on a phone.
// browser.mjs runs this.

const keys = { Enter: 13, Escape: 27, End: 35, Home: 36, ArrowLeft: 37, ArrowRight: 39 };
const open_results = ["Failed", "Inconclusive", "Stopped early", "Evidence incomplete"];

export async function check_shell({ server, targets, page, look, until, settle, fail, route_of, views, at }) {
  const { send, evaluate } = page;
  const [wide, phone] = [views[0], views.find((v) => v.width < 500)];
  let here = "";
  const step = (name) => { here = name; at(name); };
  const holds = (what, found, expected) => { if (JSON.stringify(found) !== JSON.stringify(expected)) fail(here, what, `${JSON.stringify(found)}, not ${JSON.stringify(expected)}`); };
  const press = async (key) => {
    const event = { key, code: key, windowsVirtualKeyCode: keys[key], ...(key === "Enter" ? { text: "\r" } : {}) };
    for (const type of ["keyDown", "keyUp"]) await send("Input.dispatchKeyEvent", { type, ...event });
    await settle();
  };
  const load = async () => {
    await send("Page.navigate", { url: "about:blank" });
    await send("Page.navigate", { url: server.url });
    await until("!!document.querySelector('[data-testid=suite-target]')");
    await settle();
  };
  const click = async (selector) => { await evaluate(`document.querySelector(${JSON.stringify(selector)}).click()`); await settle(); };
  const choose = async (id, value) => {
    await evaluate(`(() => { const s = document.querySelector("[data-testid=${id}]"); s.selectedIndex = [...s.options].findIndex((o) => o.textContent.split(" (")[0] === ${JSON.stringify(value)}); s.dispatchEvent(new Event("change", { bubbles: true })); })()`);
    await settle();
  };
  const type = async (text) => {
    await evaluate("(() => { const f = document.querySelector('[data-testid=suite-search]'); f.focus(); f.select(); })()");
    await send(text ? "Input.insertText" : "Input.dispatchKeyEvent", text ? { text } : { type: "keyDown", key: "Delete", code: "Delete", windowsVirtualKeyCode: 46 });
    await settle();
  };
  const rows = () => evaluate("[...document.querySelectorAll('[data-testid=suite-target]')].map((e) => Number(e.querySelector('.suite-number').textContent.match(/\\d+/)[0]))");
  const marks = () => evaluate("[...document.querySelectorAll('.suite-mark[href]')].map((e) => Number(e.textContent))");
  const number = () => evaluate("Number(document.querySelector('[data-testid=suite-target-number]')?.textContent.match(/\\d+/)?.[0] ?? 0)");
  const lit = () => evaluate("[...document.querySelectorAll('[data-testid=suite-target][aria-current], .suite-mark[aria-current]')].map((e) => Number(e.textContent.match(/\\d+/)[0]))");
  const mode = () => evaluate("document.querySelector('main').className.match(/in-(\\w+)/)[1]");
  const focused = () => evaluate("(() => { const e = document.activeElement; return e.dataset.testid ?? e.tagName; })()");
  const ids = targets.map((t) => t.target_id).sort((a, b) => a - b);

  await look(wide);
  step("the outcomes of the headline");
  await load();
  const badges = await evaluate("Object.fromEntries([...document.querySelectorAll('[data-testid=suite-target]')].map((e) => [Number(e.querySelector('.suite-number').textContent.match(/\\d+/)[0]), e.querySelector('.suite-badge').textContent]))");
  const open = ids.filter((id) => open_results.includes(badges[id]));
  holds("order", await rows(), ids);
  holds("first target", await number(), open[0] ?? ids[0]);
  holds("selected", await lit(), [open[0] ?? ids[0], open[0] ?? ids[0]]);
  const outcomes = await evaluate("[...document.querySelectorAll('.suite-outcomes button')].map((b) => b.textContent)");
  holds("sum", outcomes.reduce((sum, text) => sum + Number.parseInt(text), 0), open.length);
  if (!(await evaluate("document.querySelector('[data-testid=suite-title]').textContent")).startsWith(`${open.length} target`)) fail(here, "headline", "the headline counts other targets than the rows");
  await type("count");
  for (const [index, text] of outcomes.entries()) {
    const button = `.suite-outcomes button:nth-of-type(${index + 1})`;
    const word = text.replace(/^\d+ /, "");
    await type("");
    await click(button);
    const left = await rows();
    holds(text, left, ids.filter((id) => badges[id].toLowerCase() === word));
    holds(`${text} in the strip`, await marks(), left);
    if (!left.includes(await number())) fail(here, "selected", `the target shown is ${await number()}, which "${text}" leaves out`);
    holds("pressed", await evaluate(`document.querySelector(${JSON.stringify(button)}).getAttribute("aria-pressed")`), "true");
    await type("count");
    await click(button);
    holds("the search after a second click", await rows(), ids.filter((id) => targets.find((t) => t.target_id === id).name.includes("count")));
  }
  await click("[data-testid=suite-reset]");
  holds("reset", [await rows(), await number()], [ids, open[0] ?? ids[0]]);

  step("no target found");
  await type("no such target");
  holds("rows", [(await rows()).length, await number()], [0, 0]);
  await click("[data-testid=suite-reset-empty]");
  holds("reset", [await rows(), await number()], [ids, open[0] ?? ids[0]]);

  step("the order of the list");
  const chosen = open.at(-1);
  await click(`[data-testid=suite-target][href*="/${chosen}?"]`);
  holds("selected", [await number(), await lit()], [chosen, [chosen, chosen]]);
  await choose("suite-order", "Needs attention first");
  const sorted = [...open, ...ids.filter((id) => !open.includes(id))];
  holds("rows", await rows(), sorted);
  holds("strip", await marks(), ids);
  holds("selected", await number(), chosen);
  await click("[data-testid=pager-next]");
  holds("next in the list", await number(), sorted[open.length] ?? chosen);
  await choose("suite-order", "Target number");

  step("a filter that leaves out the target on screen");
  await click(`[data-testid=suite-target][href*="/${ids[0]}?"]`);
  await choose("suite-outcome", "Needs attention");
  holds("in its place", await number(), open[0]);
  await click("[data-testid=suite-reset]");
  holds("after the reset", await number(), ids[0]);

  step("the strip with the keyboard");
  await choose("suite-outcome", "Needs attention");
  await evaluate("document.querySelector('.suite-mark[tabindex=\"0\"]').focus()");
  const on = () => evaluate("Number(document.activeElement.closest('.suite-mark')?.textContent ?? 0)");
  await press("Home");
  holds("Home", await on(), open[0]);
  await press("ArrowRight");
  holds("Right", await on(), open[1] ?? open[0]);
  if (!(await evaluate("document.querySelector('[data-testid=suite-tip]')?.textContent ?? ''")).includes(targets.find((t) => t.target_id === (open[1] ?? open[0])).name)) fail(here, "name", "the mark in focus does not show its name");
  await press("End");
  holds("End", [await on(), await number()], [open.at(-1), open[0]]);
  await press("Enter");
  holds("Enter", [await on(), await number()], [open.at(-1), open.at(-1)]);
  holds("tab stops", await evaluate("document.querySelectorAll('.suite-mark[tabindex=\"0\"]').length"), 1);
  await click("[data-testid=suite-reset]");
  await evaluate("scrollTo(0, document.documentElement.scrollHeight)");
  await settle();
  holds("in sight at the end of the page", await evaluate("Math.round(document.querySelector('.suite-strip').getBoundingClientRect().top)"), 0);

  step("a row beside its target");
  const last = targets.at(-1);
  await load();
  await evaluate(`document.querySelector('[data-testid=suite-target][href*="/${last.target_id}?"]').focus()`);
  await press("Enter");
  holds("focus and target", [await focused(), await number(), await evaluate("document.activeElement.getAttribute('aria-current')")], ["suite-target", last.target_id, "true"]);
  await click("[data-testid=suite-expand]");
  holds("expanded", [await mode(), (await rows()).length, await number()], ["full", 0, last.target_id]);
  await click("[data-testid=pager-previous]");
  holds("stays expanded", [await mode(), await number()], ["full", ids.at(-2)]);
  await send("Page.reload");
  await until("!!document.querySelector('[data-testid=suite-target-title]')");
  await settle();
  holds("expanded after a reload", [await mode(), await number()], ["full", ids.at(-2)]);
  await click("[data-testid^=menu-]");
  // A click of the script does not move the focus, and that of a reader does.
  await evaluate("document.querySelector('[data-testid^=menu-]').focus()");
  await press("Escape");
  holds("Escape in a menu", [await evaluate("!!document.querySelector('.suite-nav-menu.open')"), await mode()], [false, "full"]);
  await press("Escape");
  holds("Escape", [await mode(), await number(), await rows()], ["split", ids.at(-2), ids]);

  step("the list and a target on a phone");
  await look(phone);
  await load();
  holds("list", [await mode(), await number(), await rows()], ["list", 0, ids]);
  await click(`.suite-mark[href*="/${ids[1]}?"]`);
  holds("target", [await mode(), await number(), (await rows()).length], ["page", ids[1], 0]);
  const line = await evaluate("[...document.querySelectorAll('[data-testid=suite-back], [data-testid=suite-target-number], .suite-pager > *')].map((e) => { const r = e.getBoundingClientRect(); return Math.round(r.top + r.height / 2); })");
  if (line.length !== 4 || Math.max(...line) - Math.min(...line) > 2) fail(here, "one line", `the way back, the number and the arrows are at ${line}`);
  await evaluate("history.back()");
  await settle();
  holds("Back", [await mode(), await rows()], ["list", ids]);
  await look(wide);
}
