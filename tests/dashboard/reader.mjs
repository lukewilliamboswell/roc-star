// What a reader does with the keyboard and the mouse, and what they see then:
// charts, source lines, the way into a check and back, and a run that stopped.
// browser.mjs runs this. No pictures are compared.
import { spawn } from "node:child_process";
import { rmSync } from "node:fs";
import { join } from "node:path";

const keys = { Enter: 13, Tab: 9, End: 35, Home: 36, ArrowLeft: 37, ArrowRight: 39 };

export function reader({ page, until, settle, fail, at, route_of, look, wide }) {
  const { send, evaluate } = page;
  const press = async (key) => {
    const event = { key, code: key, windowsVirtualKeyCode: keys[key], ...(key === "Enter" ? { text: "\r" } : {}) };
    for (const type of ["keyDown", "keyUp"]) await send("Input.dispatchKeyEvent", { type, ...event });
    await evaluate("new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done(true))))");
  };
  const address = (server, target) => `#/${route_of[target.kind]}/${target.target_id}?token=${server.token}`;
  const open = async (server, target) => {
    // Load anew, so the choices of an earlier step are gone.
    await send("Page.navigate", { url: "about:blank" });
    await send("Page.navigate", { url: `${new URL(server.url).origin}/${address(server, target)}` });
    await until(`document.querySelector("[data-testid=suite-target-title]")?.textContent === ${JSON.stringify(target.name)}`);
    await settle();
  };
  const tab = async (name) => {
    const found = await evaluate(`(() => { const tab = [...document.querySelectorAll("[role=tab], .tab")].find((e) => e.checkVisibility() && e.textContent.trim() === ${JSON.stringify(name)}); tab?.click(); return !!tab; })()`);
    await settle();
    return found;
  };
  const shown_charts = "[...document.querySelectorAll('main [role=slider]')].filter((e) => e.checkVisibility())";
  const spoken = "document.activeElement.getAttribute('aria-valuetext')";
  /** Every value of the chart that has the focus, read with the arrow keys. */
  const read_values = async (most = 40) => {
    await press("Home");
    const values = [await evaluate(spoken)];
    const last = Number(await evaluate("document.activeElement.getAttribute('aria-valuemax')"));
    for (let i = 1; i < Math.min(last, most); i++) { await press("ArrowRight"); values.push(await evaluate(spoken)); }
    return { values, last };
  };

  // How many charts the recorded rows of a target give. A target can have none:
  // a search without instrumentation runs only its examples and records no progress.
  const charts_of = {
    fuzz: (id) => `SELECT (count(*) > 0) + (count(cov_edges) > 0) AS n FROM fuzz_progress_ticks WHERE target_id=${id}`,
    profile: (id) => `SELECT count(*) > 0 AS n FROM profile_inputs WHERE target_id=${id}`,
    bench_workload: (id) => `SELECT count(*) > 0 AS n FROM bench_cases WHERE target_id=${id}`,
    model_explore: (id) => `SELECT count(*) > 0 AS n FROM model_depth_frontier WHERE target_id=${id}`,
  };

  /** Each chart is reached with Tab and gives every value to the arrow keys. */
  async function check_chart_keys(server, targets) {
    await look(wide);
    const seen = new Set();
    for (const [kind, name] of [["fuzz", "tidy is stable"], ["profile", "tidy is stable"], ["bench_workload", "count marks"], ["model_explore", "count to six"]]) {
      const target = targets.find((t) => t.kind === kind && t.name === name);
      at(`the charts of ${kind} "${name}"`);
      await open(server, target);
      const count = await evaluate(`${shown_charts}.length`);
      const [{ n: recorded }] = await server.sql(charts_of[kind](target.target_id));
      if (count < Number(recorded)) fail(`${kind} "${name}"`, "chart keys", `the recording has rows for ${recorded} charts, and ${count} take the keyboard`);
      for (let i = 0; i < count; i++) {
        const label = await evaluate(`${shown_charts}[${i}].getAttribute("aria-label")`);
        const here = `${kind} "${name}": ${label}`;
        await evaluate(`${shown_charts}[${i}].focus()`);
        if (!await evaluate(`document.activeElement === ${shown_charts}[${i}] && document.activeElement.tabIndex === 0`)) { fail(here, "chart keys", "Tab does not reach the chart"); continue; }
        const { values, last } = await read_values(4);
        if (values.some((v) => !v?.trim())) fail(here, "chart keys", `a value has no words: ${JSON.stringify(values)}`);
        await press("End");
        const [end, now] = await evaluate(`[${spoken}, Number(document.activeElement.getAttribute("aria-valuenow"))]`);
        if (now !== last) fail(here, "chart keys", `End goes to value ${now} of ${last}`);
        if (last > 1 && end === values[0]) fail(here, "chart keys", `the first and the last value are both "${end}"`);
        const readout = await evaluate("document.activeElement.closest('.chart-frame, figure, section, div:has(> .chart-readout)')?.querySelector('.chart-readout')?.textContent ?? ''");
        if (readout !== end) fail(here, "chart keys", `the screen says "${readout}" and a screen reader hears "${end}"`);
        seen.add(kind);
      }
    }
    return seen.size;
  }

  /** The focus goes into a check that is opened, and back to its row. */
  async function check_focus(server, targets) {
    const row = (t) => `document.querySelector("[data-testid=suite-target][href^='#/${route_of[t.kind]}/${t.target_id}?']")`;
    const list = async () => {
      await send("Page.navigate", { url: "about:blank" });
      await send("Page.navigate", { url: server.url });
      await until("!!document.querySelector('[data-testid=suite-target]')");
      await settle();
    };
    const focused = () => evaluate("(() => { const e = document.activeElement; return e.getAttribute('href')?.split('?')[0] ?? e.tagName.toLowerCase(); })()");
    const enter = async (target, how) => {
      await evaluate(`${row(target)}.focus()`);
      await press("Enter");
      await until(`document.querySelector("[data-testid=suite-target-title]")?.textContent === ${JSON.stringify(target.name)}`);
      await settle();
      const place = await focused();
      if (place !== "section") fail(how, "focus", `opening a check leaves the focus on ${place}, not on its content`);
      await press("Tab");
      if (!await evaluate("document.activeElement.closest('main') !== null && document.activeElement.tagName !== 'MAIN'")) fail(how, "focus", `Tab goes from the check to ${await focused()}, outside its content`);
    };
    const returned = async (target, how) => {
      await until("!!document.querySelector('[data-testid=suite-target]')");
      await settle();
      const place = await focused();
      if (place !== `#/${route_of[target.kind]}/${target.target_id}`) fail(how, "focus", `the focus is on ${place}, not on the row that was opened`);
      const box = await evaluate(`(() => { const r = ${row(target)}?.getBoundingClientRect(); return r && [r.top, r.bottom, innerHeight]; })()`);
      if (!box || box[0] < 0 || box[1] > box[2]) fail(how, "focus", "the row that was opened is outside the window");
    };
    // Beside the list the focus stays on the row, which shell.mjs checks.
    await look({ ...wide, width: 390, height: 844 });
    const far = targets.at(-2);
    at("Back to a row far down");
    await list();
    await enter(far, "a row far down");
    await evaluate("history.back()");
    await returned(far, "Back to a row far down");
    await evaluate("history.forward()");
    await until(`document.querySelector("[data-testid=suite-target-title]")?.textContent === ${JSON.stringify(far.name)}`);
    await settle();
    if (await focused() !== "section") fail("Forward to a check", "focus", `the focus is on ${await focused()}, not on its content`);

    at("back to a filtered list");
    await list();
    await evaluate("(() => { const field = document.querySelector('.suite-check-tools input'); field.focus(); })()");
    await send("Input.insertText", { text: "count" });
    await settle();
    const matches = await evaluate("document.querySelectorAll('[data-testid=suite-target]').length");
    const among = targets.filter((t) => t.name.includes("count")).at(-1);
    if (matches < 2 || matches >= targets.length) fail("a filtered list", "focus", `"count" leaves ${matches} of ${targets.length} rows`);
    await enter(among, "a row of a filtered list");
    await evaluate("document.querySelector('[data-testid=suite-back]').click()");
    await returned(among, "back to a filtered list");
    if (await evaluate("document.querySelectorAll('[data-testid=suite-target]').length") !== matches) fail("back to a filtered list", "focus", "the list is no longer filtered");
    await look(wide);
  }

  /** A button that names a source line brings that line into view. */
  async function check_line_jumps(server, targets) {
    let jumps = 0;
    for (const [view, height] of [[wide, 1000], [{ ...wide, width: 390, height: 844 }, 844]]) {
      await look({ ...view, height });
      for (const [kind, name, first] of [["profile", "the wrong crash", "Stacks & source"], ["bench_workload", "rescan marks", "Where time goes"]]) {
        const here = `the source of ${kind} "${name}" (${view.width} px)`;
        at(here);
        await open(server, targets.find((t) => t.kind === kind && t.name === name));
        if (!await tab(first)) { fail(here, "line jump", `there is no tab "${first}"`); continue; }
        const buttons = "[...document.querySelectorAll('main button')].filter((b) => b.checkVisibility() && !b.disabled && /: line \\d+$/.test(b.textContent))";
        const names = await evaluate(`${buttons}.map((b) => b.textContent.trim())`);
        if (!names.length) fail(here, "line jump", "no button names a line");
        for (const label of names) {
          // Start from somewhere else, as a reader who has scrolled does.
          await evaluate("for (const box of document.querySelectorAll('.source-scroll')) box.scrollTop = box.scrollTop > 100 ? 0 : box.scrollHeight");
          await evaluate(`${buttons}.find((b) => b.textContent.trim() === ${JSON.stringify(label)})?.click()`);
          await settle();
          const line = label.match(/\d+$/)[0];
          const place = await evaluate(`(() => {
            const row = [...document.querySelectorAll(".source-table tr.at")].find((r) => r.checkVisibility() && r.querySelector("td.line")?.textContent === "${line}");
            if (!row) return "not marked";
            const [r, box] = [row.getBoundingClientRect(), row.closest(".source-scroll").getBoundingClientRect()];
            const head = row.closest("table").tHead.getBoundingClientRect().bottom;
            if (r.top < Math.max(box.top, getComputedStyle(row.closest("table").tHead.querySelector("th")).position === "sticky" ? head : 0) - 1 || r.bottom > box.bottom + 1) return "outside the source pane";
            return r.top < 0 || r.bottom > innerHeight ? "outside the window" : "";
          })()`);
          if (place) fail(here, "line jump", `after "${label}" that line is ${place}`);
          jumps++;
        }
      }
    }
    return jumps;
  }

  /** The line of a cost joins the original sizes only. Call it on the page of
      a workload that was measured again. */
  async function check_fit(server, target) {
    const here = `the chart of "${target.name}" measured again`;
    at(here);
    await look(wide);
    await open(server, target);
    const cases = await server.sql(`SELECT x_value, probe_seq FROM bench_cases WHERE target_id=${target.target_id}`);
    const original = cases.filter((c) => Number(c.probe_seq) === 0).length;
    if (cases.length === original) return fail(here, "fit line", "nothing was measured again");
    const chart = await evaluate(`(() => {
      const stage = ${shown_charts}[0];
      stage.focus();
      const lines = [...stage.querySelectorAll("polyline")].filter((l) => l.getAttribute("stroke") === "var(--c0)" && !l.hasAttribute("stroke-dasharray")).map((l) => l.getAttribute("points").trim().split(/\\s+/))
        // The upright strokes are the error bars.
        .filter((points) => new Set(points.map((p) => p.split(",")[0])).size > 1).map((points) => points.length);
      return { lines, legend: stage.closest("div:has(.chart-keys)").querySelector(".chart-keys").innerText };
    })()`);
    if (JSON.stringify(chart.lines) !== JSON.stringify([original])) fail(here, "fit line", `the line joins ${chart.lines.join(" and ") || "no"} points, and ${original} sizes were measured at first`);
    for (const words of ["Case medians", "Repeated measurement, not in the fit"]) if (!chart.legend.includes(words)) fail(here, "fit line", `the legend does not say "${words}": ${chart.legend}`);
    const { values } = await read_values();
    const repeated = values.filter((v) => /not in the fit/i.test(v)).length;
    if (repeated !== cases.length - original) fail(here, "fit line", `${repeated} points are read as repeated, and ${cases.length - original} are: ${JSON.stringify(values)}`);
  }

  /** A suite that is stopped while a fuzz check runs: its later mutants have
      no baseline, and no page may call that a pass. */
  async function check_stopped_run({ executable, output, serve }) {
    const name = "stopped.sqlite";
    for (const end of ["", "-wal", "-shm"]) rmSync(join(output, name + end), { force: true });
    const child = spawn(executable, ["suite", `--db=${name}`, "--time=600"], { cwd: output, stdio: ["ignore", "pipe", "pipe"] });
    at("a suite that was stopped");
    let said = "";
    const started = new Promise((done, no) => {
      const hear = (chunk) => { said += chunk; if (/\] fuzz tidy is stable/.test(said)) done(); };
      child.stdout.on("data", hear);
      child.stderr.on("data", hear);
      child.once("exit", (code) => no(new Error(`the suite ended with ${code} before it was stopped: ${said}`)));
      setTimeout(() => no(new Error(`the suite did not reach the fuzz check: ${said}`)), 60000).unref();
    });
    await started.finally(() => child.kill("SIGKILL"));
    await new Promise((done) => (child.exitCode ?? child.signalCode) === null ? child.once("exit", done) : done());
    const server = await serve(["serve", join(output, name)]);
    const targets = await server.sql("SELECT t.*, s.baseline_ok FROM targets t LEFT JOIN mutant_summaries s USING(target_id) WHERE t.kind LIKE '%_mutants'");
    const kept = targets.find((t) => t.name === "rules catch a race"), lost = targets.find((t) => t.name === "tidy catches a parser crash");
    if (!lost || lost.baseline_ok !== null || kept?.baseline_ok == null) return fail("a suite that was stopped", "baseline", `it did not record what this test needs: ${JSON.stringify(targets.map((t) => [t.name, t.status, t.baseline_ok]))}`);
    for (const [target, passes] of [[kept, true], [lost, false]]) {
      const here = `mutants "${target.name}" of a suite that was stopped`;
      at(here);
      await open(server, target);
      const main = await evaluate("document.querySelector('[data-testid=suite-pane]').innerText");
      const passed = main.match(/^.*\b(?:Passed|Proved|within)\b.*$/m)?.[0];
      if (passes && !/The original target\s+Passed/.test(main)) fail(here, "baseline", "the recorded baseline passed, and the page does not say so");
      if (!passes && passed) fail(here, "baseline", `no baseline was recorded, and the page says "${passed}"`);
      if (!passes && !/Not run|No result/.test(await evaluate("document.querySelector('[data-testid=suite-pane] .suite-badge')?.innerText ?? ''"))) fail(here, "baseline", "the badge does not say that there is no result");
    }
    await send("Page.navigate", { url: server.url });
    await until("!!document.querySelector('[data-testid=suite-target]')");
    await settle();
    const line = await evaluate(`document.querySelector("[data-testid=suite-target][href^='#/mutants/${lost.target_id}?']").innerText`);
    if (/Passed|Caught/.test(line)) fail("a suite that was stopped", "baseline", `the list says "${line}"`);
  }

  return { check_chart_keys, check_focus, check_line_jumps, check_fit, check_stopped_run };
}
