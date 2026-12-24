#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { mkdir, readFile, stat, writeFile } from "node:fs/promises";
import { extname, join, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const root = resolve(scriptDir, "../..");
const axeUrl = "https://cdn.jsdelivr.net/npm/axe-core@4.10.2/axe.min.js";
const chromeCandidates = [
  process.env.CHROME_PATH,
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
  "/Applications/Chromium.app/Contents/MacOS/Chromium",
  "google-chrome",
  "chromium",
].filter(Boolean);
const chromeStartTimeoutMs = 15_000;

let screenshotsDir = null;
for (let i = 2; i < process.argv.length; i += 1) {
  if (process.argv[i] === "--screenshots-dir") {
    screenshotsDir = process.argv[i + 1] || null;
    i += 1;
  }
}

async function stopChrome(child) {
  if (child.exitCode !== null || child.signalCode !== null) return;
  child.kill();
  await new Promise((resolveExit) => child.once("exit", resolveExit));
}

const contentTypes = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".wasm": "application/wasm",
  ".css": "text/css; charset=utf-8",
};
const server = createServer(async (request, response) => {
  try {
    const pathname = decodeURIComponent(new URL(request.url, "http://localhost").pathname);
    const path = resolve(root, `.${pathname}`);
    if (path !== root && !path.startsWith(`${root}${sep}`)) throw new Error("path escapes root");
    const info = await stat(path);
    if (!info.isFile()) throw new Error("not a file");
    response.writeHead(200, { "content-type": contentTypes[extname(path)] || "application/octet-stream" });
    response.end(await readFile(path));
  } catch {
    response.writeHead(404).end("not found");
  }
});
await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
const { port } = server.address();

let chrome;
let chromeLaunchError;
for (const candidate of chromeCandidates) {
  try {
    const args = [
      "--headless=new",
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-background-networking",
      "--disable-component-update",
      "--remote-debugging-port=0",
      "about:blank",
    ];
    if (process.platform === "linux") args.unshift("--no-sandbox", "--disable-dev-shm-usage");
    chrome = spawn(candidate, args, { stdio: ["ignore", "ignore", "pipe"] });
    await new Promise((resolveStart, reject) => {
      let stderr = "";
      const fail = (error) => {
        clearTimeout(timeout);
        reject(error);
      };
      const timeout = setTimeout(() => fail(new Error(
        `timed out starting ${candidate}${stderr.trim() ? `: ${stderr.trim()}` : ""}`,
      )), chromeStartTimeoutMs);
      chrome.once("error", fail);
      chrome.once("exit", (code, signal) => fail(new Error(
        `${candidate} exited before DevTools started (${signal || code})${stderr.trim() ? `: ${stderr.trim()}` : ""}`,
      )));
      chrome.stderr.on("data", (chunk) => {
        stderr += String(chunk);
        const match = stderr.match(/DevTools listening on (ws:\/\/[^\s]+)/);
        if (!match) return;
        clearTimeout(timeout);
        chrome.off("error", fail);
        chrome.debugUrl = match[1];
        resolveStart();
      });
    });
    break;
  } catch (error) {
    chromeLaunchError = error;
    if (chrome) await stopChrome(chrome);
    chrome = null;
  }
}
if (!chrome) {
  server.close();
  console.error(`Chrome could not be started: ${chromeLaunchError?.message || "no executable found"}`);
  process.exit(2);
}

let nextId = 1;
const pending = new Map();
const events = new Map();
const socket = new WebSocket(chrome.debugUrl);
await new Promise((resolveOpen, reject) => {
  socket.addEventListener("open", resolveOpen, { once: true });
  socket.addEventListener("error", reject, { once: true });
});
socket.addEventListener("message", ({ data }) => {
  const message = JSON.parse(data);
  if (message.id) {
    const waiter = pending.get(message.id);
    if (!waiter) return;
    pending.delete(message.id);
    if (message.error) waiter.reject(new Error(message.error.message));
    else waiter.resolve(message.result);
    return;
  }
  for (const listener of events.get(message.method) || []) listener(message.params);
});
function command(method, params = {}, sessionId) {
  const id = nextId++;
  socket.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
  return new Promise((resolveCommand, reject) => pending.set(id, { resolve: resolveCommand, reject }));
}
async function evaluate(expression, sessionId) {
  const result = await command("Runtime.evaluate", {
    expression,
    returnByValue: true,
    awaitPromise: true,
  }, sessionId);
  if (result.exceptionDetails) {
    const detail = result.exceptionDetails.exception?.description || result.exceptionDetails.text;
    throw new Error(detail);
  }
  return result.result.value;
}
async function waitFor(expression, sessionId, timeoutMs = 15_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const value = await evaluate(expression, sessionId);
    if (value) return value;
    await new Promise((resolveWait) => setTimeout(resolveWait, 50));
  }
  throw new Error(`timed out waiting for ${expression}`);
}
async function pressKey(sessionId, { key, code, windowsVirtualKeyCode, modifiers = 0 }) {
  await command("Input.dispatchKeyEvent", {
    type: "rawKeyDown",
    key,
    code,
    windowsVirtualKeyCode,
    nativeVirtualKeyCode: windowsVirtualKeyCode,
    modifiers,
  }, sessionId);
  await command("Input.dispatchKeyEvent", {
    type: "keyUp",
    key,
    code,
    windowsVirtualKeyCode,
    nativeVirtualKeyCode: windowsVirtualKeyCode,
    modifiers,
  }, sessionId);
}
async function captureScreenshot(sessionId, filename) {
  if (!screenshotsDir) return;
  await mkdir(screenshotsDir, { recursive: true });
  const { data } = await command("Page.captureScreenshot", { format: "png" }, sessionId);
  await writeFile(join(screenshotsDir, filename), Buffer.from(data, "base64"));
}

async function runViewportCheck(name, viewport) {
  const { targetId } = await command("Target.createTarget", { url: "about:blank" });
  const { sessionId } = await command("Target.attachToTarget", { targetId, flatten: true });
  await command("Runtime.enable", {}, sessionId);
  await command("Page.enable", {}, sessionId);
  await command("Emulation.setDeviceMetricsOverride", {
    width: viewport.width,
    height: viewport.height,
    deviceScaleFactor: 1,
    mobile: viewport.width <= 400,
  }, sessionId);
  // Exercise the deterministic JSPI-unavailable path so the test does not
  // depend on a local Zig Wasm build while still rendering real terminal output.
  await command("Page.addScriptToEvaluateOnNewDocument", {
    source: "delete WebAssembly.Suspending;",
  }, sessionId);

  const exceptions = [];
  const listener = (params) => {
    if (params.targetId === targetId || !params.targetId) {
      exceptions.push(params.exceptionDetails?.exception?.description || params.exceptionDetails?.text || "browser exception");
    }
  };
  const list = events.get("Runtime.exceptionThrown") || [];
  list.push(listener);
  events.set("Runtime.exceptionThrown", list);

  try {
    await command("Page.navigate", { url: `http://127.0.0.1:${port}/sdk/term-demo.html` }, sessionId);
    await waitFor("Boolean(window.__reirinTerminal && window.__reirinTerminal.terminal)", sessionId);
    // Allow xterm screenReaderMode to flush the fallback message into the accessible tree.
    await waitFor(
      "Boolean(document.querySelector('.xterm-accessibility-tree')?.textContent?.includes('reirin requires Chrome or Edge 137+'))",
      sessionId,
    );

    const state = await evaluate(`(() => {
      const main = document.querySelector("main");
      const h1 = main?.querySelector("h1");
      const instructions = main?.querySelector("#terminal-instructions");
      const exitButton = main?.querySelector("#terminal-focus-exit");
      const terminalEl = main?.querySelector("#terminal");
      const textarea = terminalEl?.querySelector(".xterm-helper-textarea");
      const termRect = terminalEl?.getBoundingClientRect();
      const exitRect = exitButton?.getBoundingClientRect();
      return {
        keys: Object.keys(window.__reirinTerminal).sort(),
        screenReaderMode: window.__reirinTerminal.terminal.options.screenReaderMode,
        hasMain: Boolean(main),
        hasH1: Boolean(h1 && h1.textContent.trim().length > 0),
        hasInstructions: Boolean(instructions && instructions.textContent.includes("Ctrl+Shift+M")),
        hasExitButtonBeforeTerminal: Boolean(
          exitButton && terminalEl &&
          (exitButton.compareDocumentPosition(terminalEl) & Node.DOCUMENT_POSITION_FOLLOWING)
        ),
        textareaAriaLabel: textarea?.getAttribute("aria-label") || null,
        textareaAriaDescribedby: textarea?.getAttribute("aria-describedby") || null,
        activeClass: document.activeElement?.className || null,
        activeTag: document.activeElement?.tagName || null,
        termWidth: Math.round(termRect?.width || 0),
        termHeight: Math.round(termRect?.height || 0),
        innerWidth: window.innerWidth,
        innerHeight: window.innerHeight,
        exitInitialWidth: Math.round(exitRect?.width || 0),
        exitInitialHeight: Math.round(exitRect?.height || 0),
        accessibilityText: document.querySelector(".xterm-accessibility-tree")?.textContent || "",
      };
    })()`, sessionId);

    assert.deepEqual(state.keys, ["fitAddon", "resizeObserver", "terminal", "unsupported"]);
    assert.equal(state.screenReaderMode, true, `${name}: expected screenReaderMode === true`);
    assert.equal(state.hasMain, true, `${name}: expected <main> landmark`);
    assert.equal(state.hasH1, true, `${name}: expected <h1> inside <main>`);
    assert.equal(state.hasInstructions, true, `${name}: expected Ctrl+Shift+M instructions`);
    assert.equal(state.hasExitButtonBeforeTerminal, true, `${name}: expected focus exit button before #terminal`);
    assert.ok(state.textareaAriaLabel, `${name}: expected aria-label on terminal helper textarea`);
    assert.equal(state.textareaAriaDescribedby, "terminal-instructions", `${name}: expected aria-describedby on terminal helper textarea`);
    assert.equal(state.activeTag, "TEXTAREA", `${name}: expected terminal textarea to be focused on load`);
    assert.equal(state.termWidth, state.innerWidth, `${name}: expected full viewport width`);
    assert.equal(state.termHeight, state.innerHeight, `${name}: expected full viewport height`);
    assert.ok(state.exitInitialWidth <= 1 && state.exitInitialHeight <= 1, `${name}: expected focus exit button to be visually hidden until focused`);
    assert.ok(state.accessibilityText.includes("reirin requires Chrome or Edge 137+"), `${name}: expected accessible terminal output`);

    await captureScreenshot(sessionId, `term-demo-${name}-default.png`);

    // Run axe-core audit in-page.
    const axeResults = await evaluate(`(async () => {
      await new Promise((resolveLoad, rejectLoad) => {
        const script = document.createElement("script");
        script.src = ${JSON.stringify(axeUrl)};
        script.onload = resolveLoad;
        script.onerror = () => rejectLoad(new Error("failed to load axe-core"));
        document.head.appendChild(script);
      });
      const results = await window.axe.run(document);
      return results.violations.map((v) => ({
        id: v.id,
        impact: v.impact,
        help: v.help,
        nodes: v.nodes.map((n) => ({ html: n.html, target: n.target, failureSummary: n.failureSummary })),
      }));
    })()`, sessionId);

    assert.equal(
      axeResults.length,
      0,
      `${name}: expected zero axe-core violations, got ${JSON.stringify(axeResults, null, 2)}`,
    );

    // Verify normal Tab and Escape keys still reach xterm.js while terminal is focused.
    await evaluate(`(() => {
      window.__testTermData = [];
      window.__reirinTerminal.terminal.onData((data) => window.__testTermData.push(data));
    })()`, sessionId);
    await pressKey(sessionId, { key: "Tab", code: "Tab", windowsVirtualKeyCode: 9 });
    await pressKey(sessionId, { key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
    const routedKeys = await evaluate("window.__testTermData", sessionId);
    assert.deepEqual(routedKeys, ["\t", "\x1b"], `${name}: expected Tab and Escape to remain routed to xterm`);

    // Verify Ctrl+Shift+M moves focus out of the terminal to #terminal-focus-exit.
    // CDP modifiers: 2 = Ctrl, 8 = Shift => 10.
    await pressKey(sessionId, { key: "M", code: "KeyM", windowsVirtualKeyCode: 77, modifiers: 10 });
    const afterExit = await evaluate(`(() => {
      const exitButton = document.querySelector("#terminal-focus-exit");
      const rect = exitButton.getBoundingClientRect();
      const textarea = document.querySelector(".xterm-helper-textarea");
      return {
        activeId: document.activeElement?.id || null,
        width: Math.round(rect.width),
        height: Math.round(rect.height),
        textareaTabIndex: textarea?.tabIndex,
        dataAfterShortcut: window.__testTermData,
      };
    })()`, sessionId);
    assert.equal(afterExit.activeId, "terminal-focus-exit", `${name}: expected Ctrl+Shift+M to focus #terminal-focus-exit`);
    assert.ok(afterExit.width > 20 && afterExit.height > 15, `${name}: expected #terminal-focus-exit to become visible on focus`);
    assert.equal(afterExit.textareaTabIndex, -1, `${name}: expected terminal textarea to be removed from tab order while focus is exited`);
    assert.deepEqual(afterExit.dataAfterShortcut, ["\t", "\x1b"], `${name}: expected Ctrl+Shift+M not to leak input into terminal`);

    await captureScreenshot(sessionId, `term-demo-${name}-focus-exit.png`);

    // Verify unmodified Tab from #terminal-focus-exit does not re-trap focus in the terminal.
    await pressKey(sessionId, { key: "Tab", code: "Tab", windowsVirtualKeyCode: 9 });
    const afterTab = await evaluate(`(() => ({
      activeId: document.activeElement?.id || null,
      activeTag: document.activeElement?.tagName || null,
      inTerminal: Boolean(document.querySelector("#terminal")?.contains(document.activeElement)),
    }))()`, sessionId);
    assert.equal(afterTab.inTerminal, false, `${name}: expected Tab from focus exit control not to re-trap focus in terminal`);

    // Verify Ctrl+Shift+M on #terminal-focus-exit returns focus to the terminal.
    await evaluate("document.querySelector('#terminal-focus-exit').focus()", sessionId);
    await pressKey(sessionId, { key: "M", code: "KeyM", windowsVirtualKeyCode: 77, modifiers: 10 });
    const afterReturn = await evaluate(`(() => ({
      activeTag: document.activeElement?.tagName || null,
      inTerminal: Boolean(document.querySelector("#terminal")?.contains(document.activeElement)),
      textareaTabIndex: document.querySelector(".xterm-helper-textarea")?.tabIndex,
    }))()`, sessionId);
    assert.equal(afterReturn.inTerminal, true, `${name}: expected Ctrl+Shift+M on exit button to return focus to terminal`);
    assert.equal(afterReturn.activeTag, "TEXTAREA", `${name}: expected terminal textarea to regain focus`);
    assert.equal(afterReturn.textareaTabIndex, 0, `${name}: expected terminal textarea tabIndex restored to 0`);

    assert.equal(exceptions.length, 0, `${name}: unexpected browser exceptions: ${exceptions.join("; ")}`);
    console.log(`term-demo accessibility (${name} ${viewport.width}x${viewport.height}) passed`);
  } finally {
    events.set("Runtime.exceptionThrown", list.filter((entry) => entry !== listener));
    await command("Target.closeTarget", { targetId });
  }
}

try {
  await runViewportCheck("desktop", { width: 1280, height: 800 });
  await runViewportCheck("reflow-320", { width: 320, height: 640 });
} finally {
  socket.close();
  await stopChrome(chrome);
  server.close();
}
