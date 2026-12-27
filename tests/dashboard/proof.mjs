// What the page of a proof says about an input that breaks a claim: which other
// inputs break it, what the offered test asserts, and the same bits for a
// reader who sees them and for one who hears them. browser.mjs runs this. It
// takes about five seconds.

/** The claims of "claims that compare a byte". `breaks` tells which bytes
    break a claim; without it the page must not say which others do. */
const comparisons = [
  { name: "x < 201", breaks: (x) => x >= 201 },
  { name: "x <= 230", breaks: (x) => x > 230 },
  { name: "x > 9", breaks: (x) => x <= 9 },
  { name: "x >= 10", breaks: (x) => x < 10 },
  { name: "x == 7", breaks: (x) => x !== 7 },
  { name: "x < 255", breaks: (x) => x === 255 },
  { name: "x >= 0 when signed", signed: true, breaks: (x) => x < 0 },
  { name: "x < 100 when signed", signed: true, breaks: (x) => x >= 100 },
  { name: "x > 5 and x < 200" },
  { name: "not x > 5" },
  { name: "x < 200 given x > 100" },
];

/** The values that a sentence of advice says break the claim, or null. */
function said_to_break(advice) {
  const only = advice.match(/only (-?\d+) breaks it/);
  if (only) return [Number(only[1])];
  const range = advice.match(/Every value from (-?\d+) to (-?\d+)(?: except (-?\d+))? breaks it/) ?? advice.match(/Every value in the declared range, (-?\d+) to (-?\d+), breaks it/);
  if (!range) return null;
  const [first, last] = [Number(range[1]), Number(range[2])];
  return Array.from({ length: last - first + 1 }, (_, i) => first + i).filter((x) => range[3] === undefined || x !== Number(range[3]));
}

export async function check_proof({ server, targets, page, look, until, settle, fail, views, at }) {
  const { send, evaluate } = page;
  const [wide, phone] = [views[0], views.find((v) => v.width < 500)];
  let here = "";
  const step = (name) => { here = name; at(name); };
  const holds = (what, found, expected) => { if (JSON.stringify(found) !== JSON.stringify(expected)) fail(here, what, `${JSON.stringify(found)}, not ${JSON.stringify(expected)}`); };
  const text = (selector) => evaluate(`document.querySelector(${JSON.stringify(selector)})?.textContent.trim() ?? ""`);
  const open = async (name) => {
    step(name);
    const target = targets.find((t) => t.name === name && t.kind === "solve");
    if (!target) { fail(here, "fact", "the recording has no such target"); return false; }
    await send("Page.navigate", { url: "about:blank" });
    await send("Page.navigate", { url: server.url.replace("#/suite", `#/solve/${target.target_id}`) });
    await until("!!document.querySelector('[data-testid=check-next]')");
    await settle();
    return true;
  };
  const choose = async (index) => {
    await evaluate(`(() => { const s = document.querySelector('.check-figure select'); s.selectedIndex = ${index}; s.dispatchEvent(new Event("change", { bubbles: true })); })()`);
    await settle();
  };
  /** The drawings and the words in one element, as a screen reader has them. */
  const heard = async (selector) => {
    const { root } = await send("DOM.getDocument", {});
    const { nodeId } = await send("DOM.querySelector", { nodeId: root.nodeId, selector });
    if (!nodeId) return { drawings: [], digits: [] };
    const { node } = await send("DOM.describeNode", { nodeId });
    const { nodes } = await send("Accessibility.getFullAXTree", {});
    const by_id = new Map(nodes.map((n) => [n.nodeId, n]));
    const out = { drawings: [], digits: [] };
    const walk = (n) => {
      if (!n) return;
      if (!n.ignored && ["image", "img"].includes(n.role?.value)) out.drawings.push(n.name?.value ?? "");
      if (!n.ignored && n.role?.value === "StaticText" && /^[01]$/.test(n.name?.value.trim())) out.digits.push(n.name.value.trim());
      for (const child of n.childIds ?? []) walk(by_id.get(child));
    };
    walk(nodes.find((n) => n.backendDOMNodeId === node.backendNodeId));
    return out;
  };
  const spoken = "Unsigned 8-bit value 200. Binary 1 1 0 0 1 0 0 0, most significant bit first. Bits 7, 6 and 3 are set.";

  if (await open("every byte is below 200")) {
    for (const view of [wide, phone]) {
      await look(view);
      await settle();
      const seen = await evaluate(`(() => {
        const figure = document.querySelector(".check-figure");
        const claim = figure.querySelector("[data-testid=proof-false]");
        const result = getComputedStyle(claim.querySelector("strong")).color;
        const cells = [...figure.querySelectorAll(".proof-bits > div:first-of-type > div")];
        const middle = (e) => { const r = document.createRange(); r.selectNodeContents(e); const b = r.getBoundingClientRect(); return b.left + b.width / 2; };
        const paints = (e) => { const s = getComputedStyle(e); return [s.color, s.backgroundColor, s.borderBottomColor].includes(result); };
        return {
          larger: parseFloat(getComputedStyle(claim).fontSize) > parseFloat(getComputedStyle(document.querySelector("[data-testid=check-advice]")).fontSize),
          bold: Number(getComputedStyle(claim).fontWeight) >= 600,
          coloured: cells.filter(paints).length,
          answer_differs: getComputedStyle(claim).color !== result,
          cells: cells.length,
          aligned: cells.every((c) => Math.abs(middle(c.querySelector("span")) - middle(c.querySelector("small"))) < 1),
          caption: figure.querySelector("[data-testid=check-caption]").innerText,
          sum: figure.querySelector("[data-testid=proof-bits]").innerText,
        };
      })()`);
      holds(`the figure at ${view.width} px`, seen, { larger: true, bold: true, coloured: 0, answer_differs: true, cells: 8, aligned: true, caption: "0xC8 · 8 bits", sum: "x = 128 + 64 + 8 = 200" });
    }
    await look(wide);
    holds("the figure to a screen reader", await heard(".check-figure"), { drawings: [spoken], digits: [] });
    holds("the first sentence", await text("[data-testid=check-sentence]"), "Claim every byte is below 200 is false for x = 200.");
    holds("the inputs that break the claim", said_to_break(await text("[data-testid=check-advice]"))?.length, 56);
    if (/declared range/.test(await text("[data-testid=check-unchecked]"))) fail(here, "limit", "the page says that inputs were left out, and the claim is about every byte");
    const above = await evaluate("document.querySelector('[data-testid=check-copy-roc]')?.parentElement.previousElementSibling?.textContent ?? ''");
    for (const words of ["a function from U8 to Bool", "This example expects True for x = 200.", "accepts 199 and rejects 200", "Run the proof again to cover the full range."]) if (!above.includes(words)) fail(here, "test", `directly above the copy button there is no "${words}": "${above}"`);
    const tab = async (name) => { await evaluate(`[...document.querySelectorAll("[role=tab]")].find((e) => e.textContent.trim() === ${JSON.stringify(name)}).click()`); await settle(); };
    await tab("Bits");
    holds("the readings", await text("[data-testid=solve-readings]"), "unsigned 200 · signed -56 · hex 0xC8 · binary 1100 1000");
    holds("the small drawing to a screen reader", await heard(".suite-bit-row"), { drawings: [spoken], digits: [] });
    await tab("Solver work");
    const work = await text(".chart-bullet-name");
    if (!/^[\d,]+ conflicts? · limit 1,000,000$/.test(work)) fail(here, "words", `the work of the solver is "${work}"`);
  }

  if (await open("some bytes below 100")) {
    const target = targets.find((t) => t.name === here);
    const values = (await server.sql(`SELECT v.value_u64 AS n FROM solve_variables v JOIN solve_claims c USING(claim_id) WHERE c.target_id=${target.target_id} ORDER BY v.solution_index`)).map((r) => Number(r.n));
    if (!values.includes(0)) fail(here, "fact", "no solution is zero, so its drawing is not checked");
    const shapes = [];
    for (const [index, n] of values.entries()) {
      await choose(index);
      const [cells, tables, top, sum] = await evaluate("(() => { const f = document.querySelector('.check-figure'); return [[...f.querySelectorAll('.proof-bits > div:first-of-type span')].map((e) => e.textContent).join(''), f.querySelectorAll('table').length, Math.round(f.querySelector('select').getBoundingClientRect().top + scrollY), f.querySelector('[data-testid=proof-bits]')?.textContent]; })()");
      holds(`the bits of ${n}`, cells, n.toString(2).padStart(8, "0"));
      const ones = [...n.toString(2)].filter((d) => d === "1").length;
      if (!(ones === 0 ? sum === "No bits set" : sum?.split(" = ").length === (ones === 1 ? 2 : 3))) fail(here, "words", `the sum for ${n} is "${sum}"`);
      shapes.push(`${cells.length} cells, ${tables} tables, selector at ${top}`);
    }
    holds("the shapes of the figure for each solution", [...new Set(shapes)].length, 1);
  }

  if (await open("two bytes add up to a byte")) {
    const code = await text("[data-testid=check-roc]");
    if (!code.startsWith("## Claim \"two bytes add up to a byte\" crashes or overflows for ")) fail(here, "test", `the test does not name the answer: ${code.split("\n")[0]}`);
    holds("the names in the test", [...code.matchAll(/^ +(\w+) = /gm)].map((m) => m[1]), ["input_2", "input_3"]);
  }

  if (await open("claims that compare a byte")) {
    const names = await evaluate("[...document.querySelector('.check-figure select').options].map((o) => o.textContent)");
    holds("the number of claims", names.length, comparisons.length);
    const target = targets.find((t) => t.name === here);
    const values = Object.fromEntries((await server.sql(`SELECT c.name, v.value_u64 AS n FROM solve_variables v JOIN solve_claims c USING(claim_id) WHERE c.target_id=${target.target_id}`)).map((r) => [r.name, r.n]));
    for (const { name, signed, breaks } of comparisons) {
      const index = names.findIndex((n) => n.startsWith(`${name}: `));
      if (index < 0) { fail(here, "fact", `the page has no claim "${name}"`); continue; }
      await choose(index);
      holds(`the input of "${name}"`, await text(".check-figure h2"), `x = ${values[name]}`);
      const advice = await text("[data-testid=check-advice]");
      const bytes = Array.from({ length: 256 }, (_, x) => (signed ? x - 128 : x));
      const expected = breaks ? bytes.filter(breaks) : null;
      if (JSON.stringify(said_to_break(advice)) !== JSON.stringify(expected)) fail(here, "advice", `for "${name}" the page says "${advice}"`);
      if (!breaks && /range|only|every value|at least|at most/i.test(advice)) fail(here, "advice", `"${name}" is more than one comparison, and the page says "${advice}"`);
    }
  }
  await look(wide);
}
