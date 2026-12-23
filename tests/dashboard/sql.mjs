// The SQL page: what its saved queries say about a recording, the way back from
// a link in a result, and the page on a phone.
// browser.mjs runs this.

/** Goals in every state, in place of the tables of a recording, and what the page says about each. */
const goals = [
  // [goal, kind, status, inputs attempted, hits, what the query says]
  ["missed", "fuzz", "verified", 40, 0, "Not reached"],
  ["failing", "fuzz", "finding", 40, 2, "Reached only by a failing input"],
  ["going", "fuzz", "running", 40, 0, "Not reached yet"],
  ["stopped", "fuzz", "error", 40, 0, "Not reached before the target stopped"],
  ["untried", "fuzz", "error", 0, 0, "Not checked"],
  ["absent", "trace", "nothing_to_check", 0, 0, "Not evaluated"],
  ["old absent", "trace", "verified", 0, 0, "Not evaluated"],
  ["replayed", "trace", "verified", 3, 0, "Not reached"],
];
const rules = [
  // [goal, verdict, extent, what ended the search, what the query says]
  ["found", "reached", "Bounded", "max_steps", null],
  ["nowhere", "unreached", "Exhausted", null, "Never reached"],
  ["beyond", "unreached_bounded", "Bounded", "max_steps", "Not reached in the part checked"],
  ["left out", "unchecked", "Bounded", "max_states", "Not checked"],
];

const value = (x) => x === null ? "NULL" : typeof x === "number" ? String(x) : `'${x.replaceAll("'", "''")}'`;
const table = (name, columns, rows) => `${name}(${columns}) AS (VALUES ${rows.map((row) => `(${row.map(value).join(",")})`).join(",")})`;

/** The recorded tables that the goals query reads, made up from the lists above. */
const made_up = () => {
  const id = (i) => i + 1;
  const rule = (i) => goals.length + i + 1;
  return "WITH " + [
    table("targets", "target_id,seq_order,name,kind,status", [...goals.map(([name, , status], i) => [id(i), id(i), name, "fuzz", status]), ...rules.map(([name], i) => [rule(i), rule(i), name, "model_explore", "inconclusive"])]),
    table("notes", "target_id,code", goals.flatMap(([, kind], i) => kind === "trace" ? [[id(i), "trace_target"]] : [])),
    // The last one is reached, and the one before it is not required.
    table("fuzz_goals", "target_id,name,required,reached,hit_inputs", [...goals.map(([name, , , , hits], i) => [id(i), name, 1, 0, hits]), [1, "optional", 0, 0, 0], [1, "met", 1, 1, 5]]),
    table("v_assurance_summary", "target_id,status,fuzz_attempted,fuzz_examples_total", goals.map(([, , status, attempted], i) => [id(i), status, attempted, 0])),
    table("model_rules", "target_id,name,rule_kind,verdict,hit_count", rules.map(([name, verdict], i) => [rule(i), name, i % 2 ? "sometimes" : "step_sometimes", verdict, 0])),
    table("model_runs", "target_id,extent,bounded_reason", rules.map(([, , extent, reason], i) => [rule(i), extent, reason])),
  ].join(",\n");
};

export function sql_page({ page, until, settle, fail, at, look, wide }) {
  const { send, evaluate } = page;

  const open = async (server) => {
    await send("Page.navigate", { url: "about:blank" });
    await send("Page.navigate", { url: `${new URL(server.url).origin}/#/sql?token=${server.token}` });
    await until("!!document.querySelector('.suite-sql-saved button')");
    await settle();
  };

  /** Run every saved query, and hold the one about goals to its words. */
  async function check_saved_queries(server) {
    at("saved queries");
    await open(server);
    const saved = Object.fromEntries(await evaluate("[...document.querySelectorAll('.suite-sql-saved button')].map((b) => [b.textContent.trim(), b.title])"));
    const answers = {};
    for (const [name, statement] of Object.entries(saved)) {
      try { answers[name] = await server.sql(statement); } catch (error) { fail("saved queries", "query", `"${name}" does not run: ${error.message}`); }
    }
    const lock = (answers["Suite overview"] ?? []).find((row) => row.name === "the recorded lock");
    if (lock?.stored_kind !== "fuzz" || lock?.display_kind !== "Trace") fail("saved queries", "kind", `the overview calls a trace ${JSON.stringify(lock)}`);
    const query = saved["Unreached and unevaluated goals"];
    if (!query) return fail("saved queries", "goals", "no query lists the goals");
    const recorded = (answers["Unreached and unevaluated goals"] ?? []).find((row) => row.target_name === "the recorded lock");
    if (recorded?.evaluation !== "Not evaluated" || recorded?.hits !== null) fail("saved queries", "goals", `a trace without a recording is ${JSON.stringify(recorded)}`);
    // The query's own subqueries read the made-up tables too.
    const said = new Map((await server.sql(`${made_up()}\n${query}`)).map((row) => [row.goal_name, row]));
    for (const [name, evaluation] of [...goals, ...rules].map((goal) => [goal[0], goal.at(-1)])) {
      if ((said.get(name)?.evaluation ?? null) !== evaluation) fail("saved queries", "goals", `the goal "${name}" is ${said.get(name)?.evaluation ?? "left out"}, not ${evaluation ?? "left out"}`);
    }
    for (const name of ["optional", "met"]) if (said.has(name)) fail("saved queries", "goals", `the goal "${name}" is listed`);
    if (said.get("beyond")?.search_limit !== "max_steps") fail("saved queries", "goals", "a goal of a model does not name the limit of its search");
    return Object.keys(saved).length;
  }

  const press = async (key, code, text) => {
    for (const type of ["keyDown", "keyUp"]) await send("Input.dispatchKeyEvent", { type, key, code: key, windowsVirtualKeyCode: code, ...(text ? { text } : {}) });
    await settle();
  };
  const click = async (name) => {
    const found = await evaluate(`(() => { const b = [...document.querySelectorAll(".suite-sql-view button")].find((e) => e.checkVisibility() && e.textContent.trim() === ${JSON.stringify(name)}); b?.click(); return !!b; })()`);
    if (!found) fail(where, "button", `there is no button "${name}"`);
    await settle();
    return found;
  };
  let where = "";
  const name = (text) => { where = text; at(text); };
  const answered = () => until("!!document.querySelector('.suite-sql-results tbody tr')");

  /** The link in focus: its row and column on the page, and whether it is in sight. */
  const focused = () => evaluate(`(() => {
    const [cell, box] = [document.activeElement.closest(".suite-sql-results td"), document.activeElement.getBoundingClientRect()];
    const inner = document.activeElement.closest(".suite-table-wrap")?.getBoundingClientRect();
    const head = document.querySelector(".suite-sql-results thead")?.getBoundingClientRect();
    return { at: cell && [cell.parentElement.sectionRowIndex, cell.cellIndex], on: document.activeElement.textContent.slice(0, 40), pages: document.querySelector(".suite-sql-results [role=status]:has(~ button)")?.textContent ?? "",
      seen: box.top >= Math.max(0, inner?.top ?? 0, head?.height ? head.bottom - 1 : 0) - 1 && box.bottom <= Math.min(innerHeight, inner?.bottom ?? innerHeight) + 1 };
  })()`);

  /** Follow the last link of a result with the keyboard and come back, on a
      page of its own and as a list. */
  async function check_way_back(server) {
    let tried = 0;
    // The fixture uses the host's counters. Check the expected query against
    // the recording so a missing button is still a failure.
    const [run] = await server.sql("SELECT counter_backend, EXISTS(SELECT 1 FROM notes WHERE code='no_pmu') AS no_pmu FROM run_meta");
    const byCase = run.counter_backend && run.counter_backend !== "none" && !Number(run.no_pmu) ? "CPU speed by case" : "Run times by case";
    for (const [width, height, query, list, next] of [[1440, 900, "Bench case summary", false, true], [1440, 900, byCase, false, false], [390, 844, "Bench case summary", true, true], [320, 700, "Targets needing attention", false, false]]) {
      name(`back to "${query}" (${width} px${list ? ", as a list" : ""})`);
      await look({ ...wide, width: 1440 });
      await open(server);
      if (!await click(query)) continue;
      await answered();
      await look({ ...wide, width, height });
      if (list) await click("List");
      if (next) await click("Next");
      const before = await evaluate(`(() => { const links = [...document.querySelectorAll(".suite-sql-results tbody a")]; const link = links.at(-1); link?.focus(); return link && links.filter((l) => l.href === link.href).length; })()`);
      await settle();
      const left = await focused();
      if (!before || !left.at) { fail(where, "way back", "the result has no link"); continue; }
      await press("Enter", 13, "\r");
      if (!await until("!!document.querySelector('[data-testid=suite-target-title]')")) { fail(where, "way back", "the link does not lead to a target"); continue; }
      await settle();
      await evaluate("history.back()");
      await answered();
      await settle();
      const back = await focused();
      if (JSON.stringify([back.at, back.pages]) !== JSON.stringify([left.at, left.pages])) fail(where, "way back", `left row and column ${left.at} (${left.pages}), and came back to ${back.at ?? `"${back.on}"`} (${back.pages})`);
      else if (!back.seen) fail(where, "way back", "the link in focus is out of sight");
      tried++;
    }
    await look(wide);
    return tried;
  }

  /** On a phone the records follow their count, and only the page scrolls up and down. */
  async function check_phone(server) {
    for (const width of [320, 390]) {
      name(`the SQL page (${width} px)`);
      await look({ ...wide, width, height: 844 });
      await open(server);
      const shown = (selector) => evaluate(`!!document.querySelector(${JSON.stringify(selector)})?.checkVisibility()`);
      const says = await evaluate("document.querySelector('.suite-sql-view').innerText");
      if (!says.includes("Choose a saved query, then press Run query")) fail(where, "saved query", "the page does not say how to run a saved query");
      await evaluate(`(() => { const s = document.querySelector("select[data-testid=suite-sql-pick], [data-testid=suite-sql-pick] select"); s.selectedIndex = [...s.options].findIndex((o) => o.textContent === "Targets needing attention"); s.dispatchEvent(new Event("change", { bubbles: true })); })()`);
      await settle();
      if (!await shown("[data-testid=suite-sql-text]")) fail(where, "editor", "a query that has not run is out of sight");
      await click("Run query");
      await answered();
      await settle();
      if (await shown("[data-testid=suite-sql-text]")) fail(where, "editor", "the editor stays open over the result of a saved query");
      for (const as of ["Table", "List"]) {
        await click(as);
        const found = await evaluate(`(() => {
          const [box, count] = [document.querySelector(".suite-sql-results .suite-table-wrap"), document.querySelector("[data-testid=suite-sql-extent]")];
          const row = box.querySelector("tbody tr"), style = getComputedStyle(box);
          const cells = [...box.querySelectorAll("tbody td")];
          return { inner: box.scrollHeight - box.clientHeight, gap: Math.round(row.getBoundingClientRect().top - count.getBoundingClientRect().bottom), top: Math.round(row.getBoundingClientRect().top + scrollY),
            cut: cells.filter((c) => c.getBoundingClientRect().right > innerWidth + 1).length, page: document.documentElement.scrollWidth - innerWidth, pressed: [...document.querySelectorAll(".suite-sql-results [role=group] [aria-pressed=true]")].map((b) => b.textContent.trim()).join() };
        })()`);
        if (found.inner > 1) fail(where, "scrolling", `the ${as} view scrolls ${found.inner} px inside the page`);
        if (found.gap > 60) fail(where, "first record", `the first record of the ${as} view is ${found.gap} px below the count`);
        if (found.top > 844) fail(where, "first record", `the first record of the ${as} view is at ${found.top} px, below the first screen`);
        if (found.page > 0 || (as === "List" && found.cut)) fail(where, "width", `the ${as} view is wider than the screen`);
        if (found.pressed !== as) fail(where, "pressed", `"${found.pressed}" is pressed, not "${as}"`);
      }
      await click("Edit SQL");
      if (!await shown("[data-testid=suite-sql-text]")) fail(where, "editor", '"Edit SQL" does not open the editor');
    }
    await look(wide);
  }

  return { check_saved_queries, check_way_back, check_phone };
}
