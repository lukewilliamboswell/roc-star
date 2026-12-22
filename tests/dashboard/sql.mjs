// The SQL page: what its saved queries say about a recording.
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

export function sql_page({ page, until, settle, fail, at }) {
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

  return { check_saved_queries };
}
