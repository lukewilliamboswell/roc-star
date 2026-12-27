// Open every page of a recording in Chrome and check what a reader sees.
//
//   node tests/dashboard/browser.mjs EXECUTABLE RECORDING OUTPUT_DIR [CHROME]
//
// EXECUTABLE made RECORDING. Pages come from a read-only server, as a user
// opens a saved report; measurements run on a copy of the recording. OUTPUT_DIR gets
// `findings.json`, `offered.json` with the commands and snippets the dashboard
// offers, and `screenshots/` for a person to look at. Nothing compares the
// pictures. With ONLY=motion it checks only what moves between checks,
// with ONLY=panes only what the page of a target says and leads to, and with
// ONLY=keys or ONLY=proof only the way of a keyboard or the page of a proof. Exits 1 when a check fails and 2 when the test itself cannot run.
import { spawn } from "node:child_process";
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { findChrome, openPage, sleep } from "../../report/dev/chrome.mjs";
import { audit_source, cut_off_source, drawn_states_source } from "./audit.mjs";
import { check_keys } from "./keys.mjs";
import { check_motion, check_overview_motion } from "./motion.mjs";
import { reader } from "./reader.mjs";
import { sql_page } from "./sql.mjs";
import { check_panes } from "./panes.mjs";
import { check_proof } from "./proof.mjs";
import { check_shell } from "./shell.mjs";

const [executable, recording, output, chrome] = process.argv.slice(2);
if (!output) { console.error("usage: node tests/dashboard/browser.mjs EXECUTABLE RECORDING OUTPUT_DIR [CHROME]"); process.exit(2); }
const here = dirname(fileURLToPath(import.meta.url));
const shots = join(output, "screenshots");
mkdirSync(shots, { recursive: true });

const views = [
  { name: "desktop light", width: 1440, height: 900, theme: "light" },
  { name: "desktop dark", width: 1440, height: 900, theme: "dark" },
  { name: "phone light", width: 390, height: 844, theme: "light" },
  { name: "phone dark", width: 390, height: 844, theme: "dark" },
];
// The pages a person reviews: one failing check of each kind.
const reviewed = ["suite", "modules", "sql", "every byte is below 200", "two workers race", "count to six", "rules miss a slow leaver", "the parser's crash", "tidy within one allocation", "rescan marks", "tidy two sizes", "profile of tidy is stable"];
const route_of = { solve: "solve", model_explore: "model", model_mutants: "mutants", fuzz: "fuzz", fuzz_mutants: "mutants", bench_workload: "bench", bench_scenario: "bench", profile: "profile" };

const failures = [];
/** One failed check: the page, the rule and what was found. */
const fail = (page, rule, detail) => failures.push({ page, rule, detail });

const page = await openPage(findChrome(chrome));
const { send, evaluate, on } = page;
const servers = [];
let where = "start";
const inflight = new Map();
const requests = [];
let quiet_since = Date.now();
const finish = (id) => { inflight.delete(id); quiet_since = Date.now(); };
// A page that is left takes its open requests with it.
on("Page.frameNavigated", (m) => { if (!m.frame.parentId) { inflight.clear(); quiet_since = Date.now(); } });
on("Network.requestWillBeSent", (m) => { inflight.set(m.requestId, m.request.url); requests.push(path_of(m.request.url)); quiet_since = Date.now(); });
on("Network.loadingFinished", (m) => finish(m.requestId));
on("Network.loadingFailed", (m) => { const url = inflight.get(m.requestId); finish(m.requestId); if (!m.canceled) fail(where, "request", `${path_of(url)} failed: ${m.errorText}`); });
on("Network.responseReceived", (m) => {
  const path = path_of(m.response.url);
  // Chrome asks for the icon itself; the page does not.
  if (m.response.status >= 400 && path !== "/favicon.ico") fail(where, "request", `${path} answered ${m.response.status}`);
});
on("Runtime.exceptionThrown", (m) => fail(where, "exception", first_line(m.exceptionDetails.exception?.description ?? m.exceptionDetails.text)));
on("Runtime.consoleAPICalled", (m) => { if (m.type === "error") fail(where, "console error", first_line(m.args.map((a) => a.value ?? a.description).join(" "))); });
const first_line = (text) => String(text).split("\n")[0];
const path_of = (url) => { try { const u = new URL(url); return u.pathname + u.search; } catch { return String(url); } };

/** Wait for `expression` to hold in the page. */
async function until(expression, milliseconds = 20000) {
  const end = Date.now() + milliseconds;
  do { if (await evaluate(expression)) return true; await sleep(25); } while (Date.now() < end);
  return false;
}
/** Wait for the page's requests to end and what they change to be drawn. */
async function settle() {
  const end = Date.now() + 20000;
  while (Date.now() < end) {
    if (inflight.size === 0 && Date.now() - quiet_since > 60 && !(await evaluate("/\\bLoading\\b.*…|Loading report data/.test(document.body.innerText)"))) {
      return evaluate("new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done(true))))");
    }
    await sleep(20);
  }
  fail(where, "loading", `still loading after 20 s${inflight.size ? `: ${[...inflight.values()].map(path_of).join(", ")}` : ""}`);
}
async function look(view) {
  await send("Emulation.setDeviceMetricsOverride", { width: view.width, height: view.height, deviceScaleFactor: 1, mobile: false });
  await send("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: view.theme }, { name: "prefers-reduced-motion", value: "reduce" }] });
  await evaluate("new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done(true))))");
}

class ServerGone extends Error {}

/** Fetch, trying again when the connection is cut while the server is busy. */
async function answer(server, url, options) {
  for (let turn = 1; ; turn++) {
    if (server.exited !== null) throw new ServerGone(`the report server ended with ${server.exited}`);
    try { return await fetch(url, options); } catch (error) {
      if (turn === 20) throw new ServerGone(`the report server does not answer: ${error.cause?.message ?? error.message}`);
      await sleep(250);
    }
  }
}

/** Start the executable's report server and return how to talk to it. */
async function serve(args) {
  const child = spawn(executable, [...args, "--no-open"], { stdio: ["ignore", "pipe", "pipe"], cwd: output });
  servers.push(child);
  const url = await new Promise((done, no) => {
    let said = "";
    const hear = (chunk) => { said += chunk; const match = said.match(/http:\/\/\S+token=\w+/); if (match) done(match[0]); };
    child.stdout.on("data", hear);
    child.stderr.on("data", hear);
    child.once("error", no);
    child.once("exit", (code) => no(new Error(`the report server exited with ${code}: ${said}`)));
  });
  const server = { url, child, exited: null };
  child.removeAllListeners("exit").once("exit", (code, signal) => { server.exited = code ?? signal; });
  const token = url.match(/token=(\w+)/)[1];
  const api = async (path, body) => {
    const response = await answer(server, `${new URL(url).origin}/api/${path}`, { method: body ? "POST" : "GET", headers: { "x-roc-star-token": token, connection: "close" }, body: body && JSON.stringify(body) });
    const text = await response.text();
    if (!response.ok) throw new Error(`/api/${path} answered ${response.status}: ${text}`);
    return JSON.parse(text);
  };
  const sql = async (statement) => { const { columns, rows } = await api("sql", { sql: statement }); return rows.map((row) => Object.fromEntries(row.map((value, i) => [columns[i], value]))); };
  return Object.assign(server, { token, api, sql });
}

const quoted = (text) => `'${String(text).replaceAll("'", "''")}'`;
const clean = (text) => String(text).replace(/\s+/g, " ").trim();
/** Recorded text as a page shows it, which sets names between backticks apart. */
const plain = (text) => clean(text).replaceAll("`", "").toLowerCase();
/** The outcomes the page states in badges, apart from the words around them. */
const badge_text = async () => clean(await evaluate(`${shown("[data-testid=suite-pane] .suite-badge")}.map((e) => e.innerText).join(" | ")`));
/** What the page says about the target, apart from the list beside it. */
const body_text = async () => clean(await evaluate("(document.querySelector('[data-testid=suite-pane]') ?? document.body).innerText"));

/** The rules in audit.mjs, each against a page that is known to break it. */
async function check_rules() {
  const html = readFileSync(join(here, "defects.html"));
  const server = createServer((request, response) => { if (request.url === "/") response.setHeader("content-type", "text/html").end(html); else { response.statusCode = 404; response.end(); } });
  await new Promise((done) => server.listen(0, "127.0.0.1", done));
  where = "known defects";
  await look(views[0]);
  await send("Page.navigate", { url: `http://127.0.0.1:${server.address().port}/` });
  await until("document.readyState === 'complete' && document.title === 'Known defects'");
  await settle();
  await sleep(100);
  await press_tab();
  const found = [...failures.splice(0).map((f) => f.rule), ...(await evaluate(audit_source)).map((d) => `${d.rule}: ${d.at}`)].sort();
  const expected = [
    "axis labels: chart \"repeated ticks\"", "broken word: td.broken", "columns: div.bench-metrics.ragged", "chart text: chart \"small text\"", "console error",
    "contrast: chart \"dark bar\"", "contrast: p.faint", "control name: button.nameless", "exception",
    "focus: button.faint-ring", "focus: button.unmarked", "overflow: p.wide", "request",
    "state names: chart \"same names\"", "state overlap: chart \"overlapping states\"", "target size: button.tiny", "text size: p.odd-size",
  ].sort();
  if (JSON.stringify(found) !== JSON.stringify(expected)) throw new Error(`the page checks do not find the known defects\nexpected ${JSON.stringify(expected, null, 1)}\nfound ${JSON.stringify(found, null, 1)}`);
  // Under a bar that stays, a small control with space around it is too small,
  // wherever the page stands.
  await evaluate(`document.body.insertAdjacentHTML("beforeend", '<p style="position: fixed; bottom: 0; right: 0; margin: 0"><button style="height: 30px">In the bar</button></p>')`);
  for (const top of [0, 200]) {
    await evaluate(`scrollTo(0, ${top})`);
    const small = (await evaluate(audit_source)).filter((d) => d.rule === "target size").map((d) => d.at).sort();
    if (small.join() !== "button.lone,button.tiny,input.named") throw new Error(`under a bar that stays, the page checks find ${small.join() || "nothing"} at ${top}px`);
  }
  server.close();
  await send("Page.navigate", { url: "about:blank" });
  await sleep(50);
  failures.length = 0;
}

/** The browser draws a focus ring only for a reader who uses the keyboard. */
async function press_tab() {
  for (const type of ["keyDown", "keyUp"]) await send("Input.dispatchKeyEvent", { type, key: "Tab", code: "Tab", windowsVirtualKeyCode: 9 });
}

const defects = new Map();
/** Audit what is on screen in every view and keep one entry per defect. */
async function audit(at) {
  await evaluate("document.querySelectorAll('details').forEach((d) => { d.open = true; })");
  await press_tab();
  for (const view of views) {
    await look(view);
    for (const { rule, at: element, detail } of await evaluate(audit_source)) {
      // The same element fails the same way with other data on other pages.
      const key = `${rule}|${element.replace(/\d+/g, "#")}`;
      const entry = defects.get(key) ?? { rule, element, detail, page: at, view: view.name, places: new Set() };
      entry.places.add(`${at} (${view.name})`);
      defects.set(key, entry);
    }
  }
  await look(views[0]);
}

async function screenshots(name) {
  for (const view of [views[0], views[3]]) {
    await look(view);
    await evaluate("window.scrollTo(0, 0)");
    const { data } = await send("Page.captureScreenshot", { format: "png", captureBeyondViewport: false });
    writeFileSync(join(shots, `${name.replace(/\W+/g, "-")}-${view.name.replace(" ", "-")}.png`), Buffer.from(data, "base64"));
  }
  await look(views[0]);
}

const tabs = "[role=tab], .bench-lens-bar .tabs button, .suite-tabs button, .tabs button";
const shown = (selector) => `[...document.querySelectorAll(${JSON.stringify(selector)})].filter((e) => e.checkVisibility())`;

/** Press every Copy button on screen; say what each put on the clipboard.
    A command in a closed disclosure is offered too. */
async function copied() {
  const found = [];
  await evaluate(`${shown("details.check-more-commands")}.forEach((e) => { e.open = true; })`);
  const labels = await evaluate(`${shown("button")}.map((e) => e.getAttribute("aria-label") ?? e.textContent.trim())`);
  for (const [index, label] of labels.entries()) {
    if (!/^Copy\b/.test(label)) continue;
    const before = await evaluate("window.__copied.length");
    await evaluate(`${shown("button")}[${index}].click()`);
    if (await until(`window.__copied.length > ${before}`, 3000)) found.push({ label, text: await evaluate("window.__copied.at(-1)") });
    else fail(where, "copy", `"${label}" copied nothing`);
  }
  return found;
}

/** Whether a text gives the recorded reason of a failure. The page says two
    reasons in words of its own, and must keep each figure and message. */
function gives_reason(text, reason) {
  if (plain(text).includes(plain(reason))) return true;
  const budget = reason.match(/^`\w+` is (\d+), over its budget of (\d+)/);
  if (budget) return plain(text).includes(`used ${budget[1]} `) && plain(text).includes(`budget was ${budget[2]}`);
  const stopped = reason.match(/^Not profiled: an input crashed with (".*")/s);
  return !!stopped && plain(text).includes(plain(`Profiling stopped when an input crashed with ${stopped[1]}`));
}

/** Facts from SQLite that the first tab of a check must show. */
async function check_facts(server, target, { first, all, badges, states }) {
  // Sizes that can never judge a limit are a fault of the benchmark, so the top
  // of the page names them and does not call the code slow.
  const [unjudged] = await server.sql(`SELECT message FROM notes WHERE target_id=${target.target_id} AND code='max_growth_cannot_be_checked'`);
  if (unjudged) {
    const sizes = (await server.sql(`SELECT CAST(x_value AS INTEGER) AS size FROM bench_cases WHERE target_id=${target.target_id} AND probe_seq=0 ORDER BY x_value`)).map((c) => c.size);
    if (!first.includes("cannot be checked") || !first.includes(`${sizes.length} sizes (${sizes.join(", ")})`)) fail(`${target.kind} "${target.name}"`, "verdict", `the page does not say that ${sizes.length} sizes cannot judge the limit`);
    if (/grows faster|over the declared/.test(all)) fail(`${target.kind} "${target.name}"`, "verdict", "a limit without a verdict is called exceeded");
  }
  const { sql } = server;
  const at = `${target.kind} "${target.name}"`;
  const has = (text, what, seen = first) => { if (!plain(seen).includes(plain(text))) fail(at, "fact", `${what} is recorded as "${clean(text)}" and is not on the page`); };
  const never = (pattern, why, seen = all) => { const match = seen.match(pattern); if (match) fail(at, "verdict", `the page says "${match[0]}", but ${why}`); };
  if (["finding", "error"].includes(target.status)) {
    if (target.failure_reason) { if (!gives_reason(first, target.failure_reason)) has(target.failure_reason, "the reason"); }
    else fail(at, "fact", "the recording has no reason for this failure");
  }
  const id = target.target_id;
  if (target.kind === "solve") {
    for (const claim of await sql(`SELECT * FROM solve_claims WHERE target_id=${id}`)) {
      has(claim.name, "a claim", all);
      if (!["Proved"].includes(claim.verdict)) never(/\b(?:Proved|Passed)\b/, `the verdict of "${claim.name}" is ${claim.verdict}`, badges);
    }
    // The page opens on the first claim that failed. proof.mjs opens the others.
    for (const { name, value_u64 } of await sql(`SELECT v.name, v.value_u64 FROM solve_variables v JOIN solve_claims c USING(claim_id) WHERE c.claim_id=(SELECT min(claim_id) FROM solve_claims WHERE target_id=${id} AND verdict='Refuted')`)) has(value_u64, `the value of ${name}`);
  } else if (target.kind === "model_explore") {
    const [run] = await sql(`SELECT * FROM model_runs WHERE target_id=${id}`);
    for (const rule of await sql(`SELECT * FROM model_rules WHERE target_id=${id}`)) has(rule.name, "a rule", rule.blamed ? first : all);
    // Without this, a graph the audit cannot read would look correct.
    const [{ recorded }] = await sql(`SELECT count(*) AS recorded FROM (SELECT from_state_id FROM model_abstract_edges WHERE target_id=${id} UNION SELECT to_state_id FROM model_abstract_edges WHERE target_id=${id})`);
    if (recorded > 0 && recorded <= 40 && states.size !== recorded) fail(at, "state graph", `${recorded} states are recorded and the graph shows ${states.size} different names`);
    if (run.extent !== "Exhausted") {
      const why = `the search ended ${run.verdict}, extent ${run.extent ?? "not recorded"}`;
      never(/\b(?:Passed|Proved|Holds)\b/, why, badges);
      never(/✓ ?Passed\b|\bHolds\b(?! up to| so far| within)/, why);
    }
    if (run.extent === "Bounded") {
      if (run.max_depth_reached < run.depth_limit) never(new RegExp(`[Bb]ounded at depth ${run.depth_limit}\\b`), `the search reached depth ${run.max_depth_reached}`);
      if (!new RegExp(`\\b(?:depth|steps?|deepest)\\b\\D{0,24}\\b${run.max_depth_reached}\\b|\\b${run.max_depth_reached} (?:steps?|events?|deep)\\b`, "i").test(all)) fail(at, "fact", `the search reached depth ${run.max_depth_reached}, which is not on the page`);
      never(/Never reached/i, "the search stopped before it could tell");
    }
  } else if (target.kind.endsWith("_mutants")) {
    const [score] = await sql(`SELECT * FROM mutant_summaries WHERE target_id=${id}`);
    if (!new RegExp(`\\b${score.killed_mutants} ?(?:/|of) ?${score.total_mutants}\\b`).test(first)) fail(at, "fact", `${score.killed_mutants} of ${score.total_mutants} mutants were killed, which is not on the page`);
    for (const { name } of await sql(`SELECT name FROM mutant_results WHERE target_id=${id} AND outcome='Survived'`)) has(name, "the surviving mutant");
  } else if (target.kind === "fuzz") {
    for (const finding of await sql(`SELECT * FROM fuzz_findings WHERE target_id=${id}`)) {
      for (const column of ["contract_expected", "contract_actual", "budget_limit", "budget_value"]) if (finding[column] != null) has(finding[column], column.replace("_", "'s "), all);
    }
  } else if (target.kind.startsWith("bench_")) {
    for (const fit of await sql(`SELECT * FROM bench_growth_fits WHERE target_id=${id} AND max_growth_declared IS NOT NULL`)) {
      if (fit.max_growth_over) never(/within (?:the |its )?declared[^.]{0,24}limit/i, `${fit.metric} grew as ${fit.class}, over the declared ${fit.max_growth_declared}`);
    }
    if (target.name === "tidy two sizes" && !/(?:not|cannot|never) (?:be )?(?:judged?|checked)/i.test(first)) fail(at, "verdict", "its declared growth limit cannot be checked, and the page does not say so");
    for (const { label } of await sql(`SELECT label FROM bench_cases WHERE target_id=${id} AND probe_seq=0`)) has(label, "a measured case", all);
  } else if (target.kind === "profile") {
    for (const match of all.matchAll(/\b(\d+(?:\.\d+)?)%/g)) if (Number(match[1]) > 100) { fail(at, "fact", `a share of the whole is shown as ${match[0]}`); break; }
  }
}

const measured_kinds = ["bench_workload", "bench_scenario", "profile"];

/** The overview has no list of linked checks, so both ends name the other. */
async function check_links(server, target) {
  const linked = await server.sql(`SELECT DISTINCT p.target_id, p.name, p.kind FROM evidence_links l JOIN targets p ON p.target_id = CASE WHEN l.from_target_id=${target.target_id} THEN l.to_target_id ELSE l.from_target_id END WHERE ${target.target_id} IN (l.from_target_id, l.to_target_id)`);
  const hrefs = await evaluate(`${shown("[data-testid=check-next] a[href]")}.map((a) => a.getAttribute("href").split("?")[0])`);
  for (const peer of linked) if (!hrefs.includes(`#/${route_of[peer.kind]}/${peer.target_id}`)) fail(`${target.kind} "${target.name}"`, "link", `the recording links it to ${peer.kind} "${peer.name}" and the page does not`);
}

/** A page names every limit its recording holds, and never denies one. */
async function check_limits(server, target, all) {
  const at = `${target.kind} "${target.name}"`;
  // A profile that stopped before its first input has no figure to distort.
  const [{ inputs }] = await server.sql(`SELECT count(*) AS inputs FROM profile_inputs WHERE target_id=${target.target_id}`);
  const measured = measured_kinds.includes(target.kind) && (target.kind !== "profile" || inputs > 0);
  const said = plain(await evaluate(`document.querySelector("[data-testid=check-unchecked]")?.innerText ?? ""`));
  const [run] = await server.sql("SELECT instrumented FROM run_meta");
  // The page says these in words of its own.
  const reworded = ["solve_redundant_given", "empty_mutant_inventory", "probabilistic_state_dedup", "symbolic_goals_unchecked", "model_crash_recovered", "walk_crash_recovered"];
  const notes = await server.sql(`SELECT code, message FROM notes WHERE severity<>'info' AND (target_id=${target.target_id}${measured ? " OR target_id IS NULL" : ""})`);
  // The note about the clock is in the words of the target, and the full text of
  // a limit that was not judged is among its notes.
  const clock_note = (kind) => (kind === "profile" ? ["hardware counters were unavailable", "the time of an input is wall time, which includes waits"] : ["hardware counters were unavailable", "growth", "cpu time of the measured", "wall times"]);
  const held = ({ code, message }) => (code === "no_pmu" ? clock_note(target.kind).every((words) => said.includes(words)) && !(target.kind === "profile" && said.includes("growth")) : code.startsWith("max_growth_") ? plain(all).includes(plain(message)) : said.includes(plain(message)));
  for (const { code, message } of notes) if (!reworded.includes(code) && !held({ code, message })) fail(at, "limit", `the recording says "${message}" and the page does not`);
  // A failure keeps its own sentence and puts the measurement warning just below it.
  const beside = plain(await evaluate(`${shown("[data-testid=check-sentence], [data-testid=check-limit]")}.map((e) => e.innerText).join(" ")`));
  if (measured && run.instrumented && !`${beside} ${said}`.includes("instrumentation was on")) fail(at, "limit", "the build was instrumented and the page does not say so");
  const top = await evaluate(`document.querySelector("[data-testid=suite-pane]")?.innerText ?? ""`);
  // A trace is stored as a fuzz check with a note, and has words of its own.
  const trace = (await server.sql(`SELECT code FROM notes WHERE target_id=${target.target_id} AND code='trace_target'`)).length > 0;
  const empty = trace ? "No recording to replay" : "NIL targets to check";
  if ((target.status === "nothing_to_check") !== top.includes(empty)) fail(at, "outcome", `the recorded status is ${target.status}, and the page says something else about having nothing to check`);
  // Nothing ran, so no fact on the page may state a result.
  if (target.status === "nothing_to_check") {
    const result = top.match(/^(?:.*\t)?(Not reached|Reached|Passed|Failed|Kept|Broken|Caught|Not caught)(?:\t.*)?$/m)?.[1];
    if (result) fail(at, "outcome", `nothing was checked, and the page states the result "${result}"`);
  }
  const kind = (await evaluate(`document.querySelector(".check-header .suite-kind")?.innerText ?? ""`)).split(" · ")[0];
  const mark = plain(await evaluate(`document.querySelector(".suite-mark[aria-current]")?.getAttribute("aria-label") ?? ""`));
  if (!mark.includes(`${plain(target.name)} (${plain(kind)})`) || !mark.startsWith(`target ${String(target.target_id).padStart(2, "0")} `)) fail(at, "outcome", `the page calls the target "${kind}", and its mark in the strip says "${mark}"`);
  if ((notes.length || target.trust_level !== "full" || (measured && run.instrumented)) && said.includes("lists nothing")) fail(at, "limit", "the page says that nothing was left out, and the recording holds a limit");
  if (target.trust_level === "caveat" && /does not (?:name|say why)/.test(said)) fail(at, "limit", "the page says that no reason is recorded, and there is one");
}

/** What the overview says about each check. */
async function check_overview(server, when) {
  const rows = await evaluate(`Object.fromEntries([...document.querySelectorAll("[data-testid=suite-target]")].map((row) => [row.getAttribute("href").match(/\\/(\\d+)/)[1], row.textContent.replace(/\\s+/g, " ").trim()]))`);
  for (const target of await server.sql("SELECT * FROM targets ORDER BY seq_order")) {
    const at = `suite${when}`;
    const row = rows[target.target_id];
    if (!row) { fail(at, "fact", `no row for ${target.kind} "${target.name}"`); continue; }
    if (!row.includes(target.name)) fail(at, "fact", `the row for target ${target.target_id} does not name "${target.name}"`);
    if (!row.startsWith(`Target ${String(target.target_id).padStart(2, "0")}${target.name}`)) fail(at, "fact", `the row for "${target.name}" does not have its number ${target.target_id}: "${row}"`);
    if (target.kind === "solve") {
      const other = await server.sql(`SELECT verdict FROM solve_claims WHERE target_id=${target.target_id} AND verdict<>'Proved'`);
      if (other.length && /✓ ?Proved|\bProved\b/.test(row)) fail(at, "verdict", `the row for "${target.name}" says Proved, and its verdict is ${other[0].verdict}`);
    }
    if (target.trust_level === "caveat" && row.includes("does not name")) fail(at, "limit", `the row for ${target.kind} "${target.name}" has a limit and does not name it`);
    if (target.trust_level !== "full" && /\bfull trust\b/i.test(row)) fail(at, "verdict", `the row for "${target.name}" claims full trust, and ${target.trust_level} is recorded`);
  }
}

const offered = { commands: [], snippets: [] };

async function visit_target(server, target) {
  const path = `/${route_of[target.kind]}/${target.target_id}`;
  const at = `${target.kind} "${target.name}"`;
  where = at;
  await evaluate(`location.hash = "#${path}?token=${server.token}"`);
  if (!await until(`[...document.querySelectorAll("h1,h2,[data-testid=suite-target-title]")].some((e) => e.textContent.includes(${JSON.stringify(target.name)}))`)) {
    fail(at, "loading", "the page never showed the check's name");
    return;
  }
  await settle();
  if (reviewed.includes(target.kind === "profile" ? `profile of ${target.name}` : target.name)) await screenshots(target.kind === "profile" ? `profile ${target.name}` : target.name);
  const first = await body_text();
  await check_links(server, target);
  let all = "", badges = "";
  const labels = await evaluate(`${shown(tabs)}.map((e) => e.textContent.trim())`);
  const clipboard = [];
  const states = new Set();
  for (const [index, label] of [...labels.entries(), ...(labels.length ? [] : [[-1, ""]])]) {
    where = label ? `${at} > ${label}` : at;
    if (index >= 0) await evaluate(`${shown(tabs)}[${index}].click()`);
    await settle();
    await audit(where);
    all += ` ${await body_text()}`;
    badges += ` | ${await badge_text()}`;
    for (const state of await evaluate(drawn_states_source)) states.add(state.replace(/,?\s*breaks the rule$/, ""));
    // Beside the list there is less room for the evidence, and least of all in
    // the narrowest window that has a list. A diagram of states keeps its size
    // there, so that its labels stay readable, and scrolls.
    for (const width of [views[0].width, 1000]) {
      await look({ ...views[0], width });
      for (const cut of await evaluate(cut_off_source)) if (width > 1000 || !cut.includes(".tall")) fail(`${where} (${width} px)`, "cut off", `${cut} is wider than its place beside the list`);
    }
    await look(views[0]);
    const alert = await evaluate("[...document.querySelectorAll('[role=alert],.status.error')].filter((e) => e.checkVisibility()).map((e) => e.innerText)[0] ?? null");
    if (alert) fail(where, "error shown", clean(alert));
    const nonsense = (await body_text()).match(/\bNaN\b|\bundefined%?(?=$| ·)|-?\bInfinity\b|\[object Object\]/);
    if (nonsense) fail(where, "error shown", `the page says "${nonsense[0]}"`);
    clipboard.push(...(await copied()).map((copy) => ({ ...copy, where })));
  }
  where = at;
  await check_limits(server, target, all);
  await check_facts(server, target, { first, all, badges, states });
  await check_offers(server, target, path, clipboard);
}

/** The commands the server sends are the commands the page copies. */
async function check_offers(server, target, path, clipboard) {
  const at = `${target.kind} "${target.name}"`;
  let commands = [];
  const detail = await server.api(path.slice(1));
  if (!Array.isArray(detail.commands)) fail(at, "commands", `/api${path} has no commands section`);
  else commands = detail.commands;
  if (target.status === "finding" && !commands.some((c) => ["replay", "rerun"].includes(c.action))) fail(at, "commands", "a failed check offers no command that shows the failure");
  for (const command of commands) {
    const failed = await outcome_of(server, target, command);
    if (failed === null) fail(at, "commands", `"${command.label}" is about ${command.subject_kind} ${command.subject_id}, which is not recorded`);
    // Only one command of each shape is run later, so each must name its subject.
    const plain = command.text.replaceAll("'\\''", "'").replaceAll("''", "'");
    if (!plain.includes(target.name) && !plain.includes(`--finding=${command.subject_id}`)) fail(at, "commands", `"${command.label}" names neither the check nor finding ${command.subject_id}: ${command.text}`);
    offered.commands.push({ page: at, shell: command.shell, action: command.action, outcome: failed ?? "unknown", text: command.text });
  }
  for (const { label, text, where: from } of clipboard) {
    if (/test template/i.test(label)) {
      if (!offered.snippets.some((s) => s.target === target.name && s.text === text)) offered.snippets.push({ page: from, target: target.name, text });
    } else if (/command/i.test(label) && !commands.some((c) => c.text === text)) {
      fail(from, "commands", `"${label}" copies a command the server did not send: ${text}`);
    }
  }
}

/** What the recording says about a command's subject: "finding", "passed", or
    a target's status. Null when the recording has no such subject. */
async function outcome_of({ sql }, target, { subject_kind, subject_id }) {
  if (subject_kind === "target") return Number(subject_id) === target.target_id ? target.status : null;
  if (subject_kind === "finding") return "finding";
  if (subject_kind === "goal" || subject_kind === "frontier") return "passed";
  // Under Example a profile lists the inputs it ran.
  const [table, key] = target.kind === "profile" ? ["profile_inputs", "input_id"] : ["fuzz_examples", "example_id"];
  const [input] = await sql(`SELECT EXISTS(SELECT 1 FROM fuzz_findings f JOIN targets t USING(target_id) WHERE t.name=${quoted(target.name)} AND t.kind='fuzz' AND i.witness_id IN (f.witness_id, f.minimized_witness_id)) AS fails FROM ${table} i WHERE ${key}=${Number(subject_id)}`);
  return input ? (input.fails ? "finding" : "passed") : null;
}

/** A section missing from a response is an error the reader sees. */
async function check_missing_sections(server, targets) {
  const removed = { solve: "claims", model_explore: "rules", model_mutants: "mutants", fuzz: "findings", bench_workload: "cases", profile: "inputs" };
  let path = null, section = null;
  on("Fetch.requestPaused", async (m) => {
    if (m.responseStatusCode !== 200 || path_of(m.request.url).split("?")[0] !== path) return send("Fetch.continueRequest", { requestId: m.requestId });
    const { body, base64Encoded } = await send("Fetch.getResponseBody", { requestId: m.requestId });
    const answer = JSON.parse(base64Encoded ? Buffer.from(body, "base64").toString() : body);
    delete answer[section];
    await send("Fetch.fulfillRequest", { requestId: m.requestId, responseCode: 200, responseHeaders: [{ name: "content-type", value: "application/json" }], body: Buffer.from(JSON.stringify(answer)).toString("base64") });
  });
  await send("Fetch.enable", { patterns: [{ urlPattern: "*/api/*", requestStage: "Response" }] });
  for (const [kind, key] of Object.entries(removed)) {
    const target = targets.find((t) => t.kind === kind);
    [path, section] = [`/api/${route_of[kind]}/${target.target_id}`, key];
    where = `${kind} "${target.name}" without its ${key} section`;
    // Load the page anew: the dashboard may keep an answer it already has.
    await send("Page.navigate", { url: "about:blank" });
    await send("Page.navigate", { url: `${new URL(server.url).origin}/#/${route_of[kind]}/${target.target_id}?token=${server.token}` });
    await until("!!document.querySelector('nav')");
    await settle();
    if (!await evaluate(`[...document.querySelectorAll("[data-testid=suite-pane] [role=alert],.status.error,.error")].some((e) => e.checkVisibility() && e.innerText.includes(${JSON.stringify(key)}))`)) fail(where, "missing section", "the page shows no error");
  }
  await send("Fetch.disable");
}

/** Measure twice on one server, from the page. */
async function check_measurements() {
  const copy = join(resolve(output), "measured.sqlite");
  copyFileSync(recording, copy);
  const server = await serve(["__suite_live", copy]);
  const targets = await server.sql("SELECT * FROM targets");
  await send("Page.navigate", { url: "about:blank" });
  await send("Page.navigate", { url: server.url });
  await until("!!document.querySelector('a[href]')");
  for (const [kind, name] of [["bench_workload", "tidy two sizes"], ["profile", "tidy is stable"]]) {
    const target = targets.find((t) => t.kind === kind && t.name === name);
    where = `${kind} "${name}" measured again`;
    await evaluate(`location.hash = "#/${route_of[kind]}/${target.target_id}?token=${server.token}"`);
    const button = "document.querySelector('[data-testid=probe-submit]')";
    if (!await until(`!!${button} && ${button}.checkVisibility()`, 10000)) {
      // The button is on the measurements tab in some layouts.
      let found = false;
      for (let i = 0; i < await evaluate(`${shown(tabs)}.length`) && !found; i++) { await evaluate(`${shown(tabs)}[${i}].click()`); await settle(); found = await evaluate(`!!${button}`); }
      if (!found) { fail(where, "measurement", "the page has no button to measure again"); continue; }
    }
    for (let turn = 1; turn <= 2; turn++) {
      if (!await until(`!!${button} && !${button}.disabled`, 30000)) { fail(where, "measurement", `the button is still disabled before measurement ${turn}`); break; }
      const before = (await server.api(`probes?target=${target.target_id}`)).probes.length;
      const several = kind === "profile" && turn === 2;
      if (several) {
        await evaluate("[...document.querySelectorAll('[role=tab]')].find((e) => /Saved inputs/.test(e.textContent))?.click()");
        await settle();
        for (const index of [0, 1]) { await evaluate(`document.querySelectorAll("[data-testid=profile-ticks] input")[${index}].click()`); await settle(); }
        const offer = await evaluate(`${button}?.textContent`);
        if (offer !== "Profile 2 selected inputs") fail(where, "measurement", `with two inputs ticked the button says "${offer}"`);
      }
      await evaluate(`${button}.click()`);
      let row = null;
      const end = Date.now() + 120000;
      while (Date.now() < end) {
        const answer = await server.api(`probes?target=${target.target_id}`);
        row = answer.probes.length > before ? answer.probes[0] : null;
        if (row && row.status !== "running" && !answer.live[0].busy) break;
        // The server is idle and the row says otherwise: it will not change.
        if (row && !answer.live[0].busy) { await sleep(1500); row = (await server.api(`probes?target=${target.target_id}`)).probes[0]; break; }
        await sleep(200);
      }
      const expected = kind === "profile" ? "verified" : target.status;
      if (!row) fail(where, "measurement", `measurement ${turn} never started`);
      else if (row.status !== expected) fail(where, "measurement", `measurement ${turn} ended as ${row.status}${row.summary ? ` (${row.summary})` : ""}, not ${expected}`);
      else if (several && (await server.sql(`SELECT count(DISTINCT witness_id) AS inputs FROM profile_inputs WHERE target_id=${target.target_id} AND probe_seq=${row.probe_id}`))[0].inputs !== 2) fail(where, "measurement", "two inputs were ticked, and the server did not measure two");
      else if (!await until(`document.body.innerText.includes("Measurement ${row.probe_id} · ")`, 5000)) fail(where, "measurement", `the page does not list measurement ${turn}`);
      await settle();
    }
    if (kind === "bench_workload" && target) {
      const repeated = await server.sql(`SELECT label FROM bench_cases WHERE target_id=${target.target_id} AND probe_seq=0`);
      if (repeated.length !== 2) fail(where, "measurement", `the original run now has ${repeated.length} cases, not 2`);
      await read.check_fit(server, target);
    }
  }
  where = "suite after measuring again";
  await evaluate(`location.hash = "#/suite?token=${server.token}"`);
  await until("!!document.querySelector('[data-testid=suite-title], h1')");
  await settle();
  await check_overview(server, " after measuring again");
}

const read = reader({ page, until, settle, fail, at: (name) => { where = name; }, route_of, look, wide: views[0] });

let broken = null;
try {
  await check_rules();
  await send("Page.addScriptToEvaluateOnNewDocument", { source: "window.__copied = []; if (navigator.clipboard) { navigator.clipboard.writeText = async (text) => { __copied.push(text); }; navigator.clipboard.write = async (items) => { for (const item of items) __copied.push(await (await item.getType('text/plain')).text()); }; }" });
  const server = await serve(["serve", resolve(recording)]);
  const targets = await server.sql("SELECT * FROM targets ORDER BY seq_order");
  if (targets.length === 0) throw new Error("the recording has no targets");
  const tools = { server, targets, page, look, until, settle, requests, fail, route_of, at: (name) => { where = name; } };
  if (process.env.ONLY === "panes") {
    await check_panes({ server, targets, page, look, until, settle, fail, views, at: tools.at });
    throw "stop";
  }
  if (process.env.ONLY === "keys") {
    await check_keys({ server, targets, page, look, until, settle, fail, route_of, views, at: tools.at });
    throw "stop";
  }
  if (process.env.ONLY === "proof") {
    await check_proof({ server, targets, page, look, until, settle, fail, views, at: tools.at });
    throw "stop";
  }
  const { moves, preloaded } = await check_motion(tools);
  console.log(`Paged through every check: ${moves} moves, ${preloaded} without a request for the check.`);
  await check_overview_motion(tools);
  await read.check_focus(server, targets);
  await check_shell({ server, targets, page, look, until, settle, fail, route_of, views, at: tools.at });
  await check_keys({ server, targets, page, look, until, settle, fail, route_of, views, at: tools.at });
  await check_panes({ server, targets, page, look, until, settle, fail, views, at: tools.at });
  await check_proof({ server, targets, page, look, until, settle, fail, views, at: tools.at });
  console.log(`Read the charts of ${await read.check_chart_keys(server, targets)} kinds of check with the keyboard, and jumped to ${await read.check_line_jumps(server, targets)} source lines.`);
  await read.check_stopped_run({ executable: resolve(executable), output: resolve(output), serve });
  const queries = sql_page({ page, until, settle, fail, at: tools.at, look, wide: views[0] });
  console.log(`Ran ${await queries.check_saved_queries(server)} saved queries, and came back to ${await queries.check_way_back(server)} links in their results.`);
  await queries.check_phone(server);
  await look(views[0]);
  if (process.env.ONLY === "motion") throw "stop";
  where = "suite";
  await send("Page.navigate", { url: server.url });
  if (!await until("!!document.querySelector('nav')")) throw new Error(`the dashboard did not start: ${JSON.stringify(failures)}`);
  await settle();
  await screenshots("suite");
  await check_overview(server, "");
  await audit("suite");
  for (const name of ["modules", "sql"]) {
    where = name;
    await evaluate(`location.hash = "#/${name}?token=${server.token}"`);
    await settle();
    await screenshots(name);
    await audit(name);
  }
  for (const target of targets) await visit_target(server, target);
  await check_missing_sections(server, targets);
  // A server that dies while it measures is a finding, not a broken test.
  await check_measurements().catch((error) => { if (!(error instanceof ServerGone)) throw error; fail(where, "server", error.message); });
} catch (error) {
  if (error !== "stop") broken = error;
} finally {
  for (const child of servers) { child.removeAllListeners("exit"); child.kill(); }
  await page.close();
}

for (const entry of defects.values()) {
  const more = entry.places.size - 1;
  failures.push({ page: `${entry.page} (${entry.view})`, rule: entry.rule, detail: `${entry.element}: ${entry.detail}${more ? ` (and ${more} more ${more === 1 ? "place" : "places"})` : ""}`, places: [...entry.places] });
}
const unique = [...new Map(failures.map((f) => [JSON.stringify([f.page, f.rule, f.detail]), f])).values()];
writeFileSync(join(output, "findings.json"), JSON.stringify(unique, null, 1));
writeFileSync(join(output, "offered.json"), JSON.stringify(offered, null, 1));
for (const { page: at, rule, detail } of unique) console.log(`FAIL ${at}: ${rule}: ${detail}`);
if (broken) { console.error(`error: the browser test stopped at ${where}: ${broken.stack}${broken.cause ? `\n${broken.cause.stack}` : ""}`); process.exit(2); }
console.log(unique.length ? `${unique.length} dashboard checks failed. Every place: ${join(output, "findings.json")}` : "Every dashboard page passed.");
process.exit(unique.length ? 1 : 0);
