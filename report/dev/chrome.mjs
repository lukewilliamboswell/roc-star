// Start headless Chrome and talk to one page over the DevTools protocol.
// Used by tests/dashboard/browser.mjs and report/dev/drive.mjs.
import { spawn } from "node:child_process";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

export const sleep = (ms) => new Promise((done) => setTimeout(done, ms));

const places = {
  darwin: ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"],
  linux: ["/usr/bin/google-chrome", "/usr/bin/google-chrome-stable", "/usr/bin/chromium", "/usr/bin/chromium-browser"],
  win32: ["PROGRAMFILES", "PROGRAMFILES(X86)", "LOCALAPPDATA"].map((name) => join(process.env[name] ?? "C:/none", "Google/Chrome/Application/chrome.exe")),
};

/** The Chrome to use: the one named, then CHROME, then where it is usually installed. */
export function findChrome(named) {
  if (named || process.env.CHROME) return named || process.env.CHROME;
  const found = (places[process.platform] ?? []).find(existsSync);
  if (!found) throw new Error("Chrome not found: install it, or name it with CHROME");
  return found;
}

/** Wait for the DevTools address. Chrome's stderr arrives in pieces, not lines. */
function devtools(child, milliseconds = 60000) {
  return new Promise((resolve, reject) => {
    let output = "";
    let settled = false;
    const settle = (error, endpoint) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (error) reject(new Error(`Chrome did not start: ${error}\n${output.slice(-4096)}`));
      else resolve(endpoint);
    };
    const timer = setTimeout(() => settle(`no DevTools address within ${milliseconds / 1000} s`), milliseconds);
    child.stderr.setEncoding("utf8");
    // The listener stays after success, to keep draining the pipe.
    child.stderr.on("data", (chunk) => {
      if (settled) return;
      output += chunk;
      const match = /^DevTools listening on (ws:\/\/\S+)\r?\n/m.exec(output);
      if (match) settle(null, new URL(match[1]));
    });
    child.once("error", (error) => settle(error.message));
    child.once("exit", (code, signal) => settle(`it exited with ${signal ?? code}`));
  });
}

/** Open one page. `on(method, handler)` subscribes to protocol events. */
export async function openPage(chrome) {
  const profile = mkdtempSync(join(tmpdir(), "roc-star-chrome-"));
  const child = spawn(chrome, ["--headless=new", "--disable-gpu", "--no-first-run", "--no-default-browser-check", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "about:blank"], { stdio: ["ignore", "ignore", "pipe"] });
  const exited = new Promise((done) => child.once("close", done));
  const close = async () => {
    child.kill();
    await Promise.race([exited, sleep(5000)]);
    // Chrome's helpers can hold files for a moment after it exits.
    try { rmSync(profile, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }); } catch {}
  };
  try {
    const endpoint = await devtools(child);
    const targets = await (await fetch(`http://${endpoint.host}/json`)).json();
    const socket = new WebSocket(targets.find((target) => target.type === "page").webSocketDebuggerUrl);
    await new Promise((done, fail) => { socket.addEventListener("open", done); socket.addEventListener("error", () => fail(new Error("cannot reach the page over DevTools"))); });
    let last = 0;
    const pending = new Map();
    const handlers = new Map();
    socket.addEventListener("message", (event) => {
      const message = JSON.parse(event.data);
      if (message.id) {
        const { method, done, fail } = pending.get(message.id);
        pending.delete(message.id);
        if (message.error) fail(new Error(`${method}: ${message.error.message}`));
        else done(message.result);
      } else for (const handler of handlers.get(message.method) ?? []) handler(message.params);
    });
    socket.addEventListener("close", () => { for (const { method, fail } of pending.values()) fail(new Error(`${method}: Chrome closed the page`)); pending.clear(); });
    const send = (method, params = {}) => new Promise((done, fail) => {
      const id = ++last;
      pending.set(id, { method, done, fail });
      socket.send(JSON.stringify({ id, method, params }));
    });
    const evaluate = async (expression) => {
      const answer = await send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true, userGesture: true });
      if (answer.exceptionDetails) throw new Error(`in the page: ${answer.exceptionDetails.exception?.description ?? answer.exceptionDetails.text}`);
      return answer.result.value;
    };
    const on = (method, handler) => handlers.set(method, [...(handlers.get(method) ?? []), handler]);
    for (const domain of ["Runtime", "Page", "Network"]) await send(`${domain}.enable`);
    return { send, evaluate, on, close };
  } catch (error) {
    await close();
    throw error;
  }
}
