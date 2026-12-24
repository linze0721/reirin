#!/usr/bin/env node
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { readFile, stat } from "node:fs/promises";
import { extname, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const root = resolve(scriptDir, "../..");
const chromeCandidates = [
  process.env.CHROME_PATH,
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
  "/Applications/Chromium.app/Contents/MacOS/Chromium",
  "google-chrome",
  "chromium",
].filter(Boolean);
const chromeStartTimeoutMs = 15_000;

async function stopChrome(process) {
  if (process.exitCode !== null || process.signalCode !== null) return;
  process.kill();
  await new Promise((resolveExit) => process.once("exit", resolveExit));
}

const contentTypes = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".wasm": "application/wasm",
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
async function waitFor(expression, sessionId, timeoutMs = 10000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const result = await command("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true }, sessionId);
    if (result.exceptionDetails) throw new Error(result.exceptionDetails.text);
    if (result.result.value) return result.result.value;
    await new Promise((resolveWait) => setTimeout(resolveWait, 25));
  }
  let diagnostic;
  try {
    diagnostic = await command("Runtime.evaluate", {
      expression: "window.__reirinBrowserTerminalTest || null",
      returnByValue: true,
    }, sessionId);
  } catch {}
  throw new Error(`timed out waiting for ${expression}; last value=${JSON.stringify(diagnostic?.result?.value)}`);
}
async function runCase(name, query, verify) {
  const { targetId } = await command("Target.createTarget", { url: "about:blank" });
  const { sessionId } = await command("Target.attachToTarget", { targetId, flatten: true });
  await command("Runtime.enable", {}, sessionId);
  await command("Page.enable", {}, sessionId);
  const exceptions = [];
  const listener = (params) => {
    if (params.targetId === targetId || !params.targetId) exceptions.push(params.exceptionDetails?.text || "browser exception");
  };
  const list = events.get("Runtime.exceptionThrown") || [];
  list.push(listener);
  events.set("Runtime.exceptionThrown", list);
  try {
    await command("Page.navigate", { url: `http://127.0.0.1:${port}/sdk/index.html?${query}` }, sessionId);
    const result = await waitFor("window.__reirinCoreTest && ['completed', 'failed', 'unsupported'].includes(window.__reirinCoreTest.state) && window.__reirinCoreTest", sessionId);
    if (exceptions.length) throw new Error(exceptions.join("; "));
    const a11yEval = await command("Runtime.evaluate", {
      expression: `(() => {
        const form = document.querySelector("form");
        const prompt = document.querySelector('input[name="prompt"]');
        const status = document.querySelector("#status");
        const timeline = document.querySelector("#timeline");
        const labels = prompt ? Array.from(prompt.labels || []) : [];
        return {
          bodyState: document.body.dataset.state || null,
          formAriaLabel: form?.getAttribute("aria-label") || null,
          promptId: prompt?.id || null,
          promptLabelCount: labels.length,
          promptLabelFor: labels[0]?.getAttribute("for") || null,
          promptLabelText: labels[0]?.textContent?.trim() || null,
          statusRole: status?.getAttribute("role") || null,
          statusAriaAtomic: status?.getAttribute("aria-atomic") || null,
          timelineHasAriaLive: timeline ? timeline.hasAttribute("aria-live") : null,
        };
      })()`,
      returnByValue: true,
    }, sessionId);
    if (a11yEval.exceptionDetails) throw new Error(a11yEval.exceptionDetails.text);
    const a11y = a11yEval.result.value;
    expect(a11y.bodyState === result.state, `unexpected body dataset state ${a11y.bodyState} (expected ${result.state})`);
    expect(a11y.formAriaLabel === "Prompt composer", `unexpected form aria-label ${JSON.stringify(a11y.formAriaLabel)}`);
    expect(a11y.promptId === "prompt", `unexpected prompt input id ${JSON.stringify(a11y.promptId)}`);
    expect(a11y.promptLabelCount === 1, `expected 1 label for prompt input, got ${a11y.promptLabelCount}`);
    expect(a11y.promptLabelFor === "prompt", `unexpected prompt label for attribute ${JSON.stringify(a11y.promptLabelFor)}`);
    expect(a11y.promptLabelText === "Prompt", `unexpected prompt label text ${JSON.stringify(a11y.promptLabelText)}`);
    expect(a11y.statusRole === "status", `unexpected #status role ${JSON.stringify(a11y.statusRole)}`);
    expect(a11y.statusAriaAtomic === "true", `unexpected #status aria-atomic ${JSON.stringify(a11y.statusAriaAtomic)}`);
    expect(a11y.timelineHasAriaLive === false, "#timeline must not set aria-live");
    verify(result);
    console.log(`browser core ${name} passed`);
  } finally {
    events.set("Runtime.exceptionThrown", list.filter((entry) => entry !== listener));
    await command("Target.closeTarget", { targetId });
  }
}
async function runPermissionAccessibilityCase() {
  const { targetId } = await command("Target.createTarget", { url: "about:blank" });
  const { sessionId } = await command("Target.attachToTarget", { targetId, flatten: true });
  await command("Runtime.enable", {}, sessionId);
  await command("Page.enable", {}, sessionId);
  await command("Fetch.enable", { patterns: [{ urlPattern: "*/sdk/browser.js" }] }, sessionId);
  const exceptions = [];
  const onException = (params) => {
    if (params.targetId === targetId || !params.targetId) exceptions.push(params.exceptionDetails?.text || "browser exception");
  };
  const mockBrowserJs = `
    export function supportsJspi() { return true; }
    export async function createReirinAgent(options) {
      const state = window.__a11yMock = {
        turnCount: 0,
        triggerPermission: null,
        finishTurn: null,
      };
      return {
        prompt(text) {
          state.turnCount += 1;
          const turnIndex = state.turnCount;
          let cancelled = false;
          let resolveTrigger;
          let resolveFinish;
          let resolveResult;
          const triggerReady = new Promise((resolve) => { resolveTrigger = resolve; });
          const finishReady = new Promise((resolve) => { resolveFinish = resolve; });
          state.triggerPermission = (request) => resolveTrigger(request);
          state.finishTurn = (delta = "done") => resolveFinish(delta);
          const result = new Promise((resolve) => { resolveResult = resolve; });
          async function* stream() {
            const request = await triggerReady;
            if (cancelled) {
              resolveResult({ stopReason: "cancelled" });
              return;
            }
            const decision = options.onPermission(request);
            await Promise.race([
              decision,
              new Promise((resolve) => {
                const check = () => cancelled ? resolve() : setTimeout(check, 10);
                check();
              }),
            ]);
            if (cancelled) {
              resolveResult({ stopReason: "cancelled" });
              return;
            }
            const delta = await finishReady;
            if (cancelled) {
              resolveResult({ stopReason: "cancelled" });
              return;
            }
            yield { type: "text_delta", delta: \`\${delta} #\${turnIndex}:\${text}\` };
            resolveResult({ stopReason: "end_turn" });
          }
          const iterable = stream();
          return {
            [Symbol.asyncIterator]() { return iterable; },
            result,
            cancel() {
              cancelled = true;
              resolveTrigger(null);
              resolveFinish(null);
            },
          };
        },
        async checkpoint() { return new Uint8Array(); },
        async close() {},
      };
    }
  `;
  const onFetchPaused = (params) => {
    void command("Fetch.fulfillRequest", {
      requestId: params.requestId,
      responseCode: 200,
      responseHeaders: [{ name: "content-type", value: "text/javascript; charset=utf-8" }],
      body: Buffer.from(mockBrowserJs, "utf8").toString("base64"),
    }, sessionId);
  };
  const exceptionList = events.get("Runtime.exceptionThrown") || [];
  exceptionList.push(onException);
  events.set("Runtime.exceptionThrown", exceptionList);
  const fetchList = events.get("Fetch.requestPaused") || [];
  fetchList.push(onFetchPaused);
  events.set("Fetch.requestPaused", fetchList);
  const evaluate = async (expression) => {
    const res = await command("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true }, sessionId);
    if (res.exceptionDetails) throw new Error(res.exceptionDetails.text);
    return res.result.value;
  };
  try {
    await command("Page.navigate", { url: `http://127.0.0.1:${port}/sdk/index.html?transport=mock` }, sessionId);
    await waitFor("window.__reirinCoreTest && window.__reirinCoreTest.state === 'ready'", sessionId);

    const initial = await evaluate(`(() => {
      const status = document.querySelector("#status");
      const alert = document.querySelector("#permission-alert");
      return {
        statusRole: status.getAttribute("role"),
        statusLive: status.getAttribute("aria-live"),
        statusAtomic: status.getAttribute("aria-atomic"),
        alertRole: alert?.getAttribute("role"),
        alertLive: alert?.getAttribute("aria-live"),
        alertAtomic: alert?.getAttribute("aria-atomic"),
        alertText: alert?.textContent,
        bodyState: document.body.dataset.state,
        activeName: document.activeElement?.getAttribute("name") || null,
      };
    })()`);
    expect(initial.statusRole === "status", `expected #status role="status", got ${initial.statusRole}`);
    expect(initial.statusLive === "polite", `expected #status aria-live="polite", got ${initial.statusLive}`);
    expect(initial.statusAtomic === "true", `expected #status aria-atomic="true", got ${initial.statusAtomic}`);
    expect(initial.alertRole === "alert", `expected #permission-alert role="alert", got ${initial.alertRole}`);
    expect(initial.alertLive === "assertive", `expected #permission-alert aria-live="assertive", got ${initial.alertLive}`);
    expect(initial.alertAtomic === "true", `expected #permission-alert aria-atomic="true", got ${initial.alertAtomic}`);
    expect(initial.alertText === "", `expected empty #permission-alert at load, got ${JSON.stringify(initial.alertText)}`);
    expect(initial.bodyState === "ready", `expected body dataset.state="ready", got ${initial.bodyState}`);
    expect(initial.activeName === "prompt", `expected initial focus on prompt input, got ${initial.activeName}`);

    // Submit prompt while input is focused; focus must transfer to #cancel.
    const afterSubmit = await evaluate(`(() => {
      const input = document.querySelector('input[name="prompt"]');
      input.focus();
      input.value = "run tool";
      document.querySelector("form").requestSubmit();
      return {
        activeId: document.activeElement?.id || null,
        state: window.__reirinCoreTest.state,
        bodyState: document.body.dataset.state,
      };
    })()`);
    expect(afterSubmit.activeId === "cancel", `expected focus on #cancel after submit, got ${afterSubmit.activeId}`);
    expect(afterSubmit.state === "running", `expected state="running" after submit, got ${afterSubmit.state}`);
    expect(afterSubmit.bodyState === "running", `expected body dataset.state="running", got ${afterSubmit.bodyState}`);

    // Trigger permission prompt and verify ARIA grouping, alert announcement, and focus entry.
    await evaluate(`window.__a11yMock.triggerPermission({
      toolCall: { title: "write_file /tmp/demo.txt", rawInput: { path: "/tmp/demo.txt" } },
      options: [
        { optionId: "allow-once", name: "Allow once" },
        { optionId: "deny", name: "Deny" },
      ],
    })`);
    await waitFor("window.__reirinCoreTest.state === 'permission'", sessionId);
    const duringPermission = await evaluate(`(() => {
      const card = document.querySelector("section.row.permission");
      const title = card?.querySelector("strong");
      const alert = document.querySelector("#permission-alert");
      return {
        cardRole: card?.getAttribute("role"),
        labelledBy: card?.getAttribute("aria-labelledby"),
        titleId: title?.id,
        titleText: title?.textContent,
        alertText: alert?.textContent,
        activeOptionId: document.activeElement?.dataset?.optionId || null,
        state: window.__reirinCoreTest.state,
        bodyState: document.body.dataset.state,
        pendingTitle: window.__reirinCoreTest.pendingPermission?.toolCall?.title || null,
      };
    })()`);
    expect(duringPermission.cardRole === "group", `expected permission card role="group", got ${duringPermission.cardRole}`);
    expect(Boolean(duringPermission.titleId) && duringPermission.labelledBy === duringPermission.titleId, `expected aria-labelledby (${duringPermission.labelledBy}) to match title id (${duringPermission.titleId})`);
    expect(duringPermission.alertText.includes("write_file /tmp/demo.txt"), `expected #permission-alert to announce tool title, got ${JSON.stringify(duringPermission.alertText)}`);
    expect(duringPermission.activeOptionId === "allow-once", `expected focus on first permission button, got ${duringPermission.activeOptionId}`);
    expect(duringPermission.state === "permission", `expected state="permission", got ${duringPermission.state}`);
    expect(duringPermission.bodyState === "permission", `expected body dataset.state="permission", got ${duringPermission.bodyState}`);
    expect(duringPermission.pendingTitle === "write_file /tmp/demo.txt", `unexpected pendingPermission title ${duringPermission.pendingTitle}`);

    // Approve permission and verify alert clears, buttons disable, and focus restores to #cancel while running.
    const afterApprove = await evaluate(`(() => {
      document.querySelector('.permission-actions button[data-option-id="allow-once"]').click();
      const buttons = [...document.querySelectorAll(".permission-actions button")];
      return {
        alertText: document.querySelector("#permission-alert").textContent,
        allDisabled: buttons.length === 2 && buttons.every((button) => button.disabled),
        activeId: document.activeElement?.id || null,
        permissionAnswer: window.__reirinCoreTest.permissionAnswer,
        pendingPermission: window.__reirinCoreTest.pendingPermission,
        state: window.__reirinCoreTest.state,
        bodyState: document.body.dataset.state,
      };
    })()`);
    expect(afterApprove.alertText === "", `expected #permission-alert cleared after approval, got ${JSON.stringify(afterApprove.alertText)}`);
    expect(afterApprove.allDisabled, "expected permission buttons to be disabled after approval");
    expect(afterApprove.activeId === "cancel", `expected focus restored to #cancel while running, got ${afterApprove.activeId}`);
    expect(afterApprove.permissionAnswer === "allow-once", `expected permissionAnswer="allow-once", got ${afterApprove.permissionAnswer}`);
    expect(afterApprove.pendingPermission === null, "expected pendingPermission cleared after approval");
    expect(afterApprove.state === "running", `expected state="running" after approval, got ${afterApprove.state}`);
    expect(afterApprove.bodyState === "running", `expected body dataset.state="running" after approval, got ${afterApprove.bodyState}`);

    await evaluate(`window.__a11yMock.finishTurn("approved")`);
    await waitFor("window.__reirinCoreTest.state === 'completed'", sessionId);
    const afterComplete = await evaluate(`({
      activeName: document.activeElement?.getAttribute("name") || null,
      state: window.__reirinCoreTest.state,
      bodyState: document.body.dataset.state,
      stopReason: window.__reirinCoreTest.stopReason,
    })`);
    expect(afterComplete.activeName === "prompt", `expected focus returned to prompt input on idle, got ${afterComplete.activeName}`);
    expect(afterComplete.state === "completed", `expected state="completed", got ${afterComplete.state}`);
    expect(afterComplete.bodyState === "completed", `expected body dataset.state="completed", got ${afterComplete.bodyState}`);
    expect(afterComplete.stopReason === "end_turn", `expected stopReason="end_turn", got ${afterComplete.stopReason}`);

    // Edge cases: empty options fallback to title with tabindex="-1", and cancel during pending permission.
    const afterSendClick = await evaluate(`(() => {
      const input = document.querySelector('input[name="prompt"]');
      const send = document.querySelector('button[type="submit"]');
      input.value = "second turn";
      send.focus();
      send.click();
      return document.activeElement?.id || null;
    })()`);
    expect(afterSendClick === "cancel", `expected focus on #cancel after Send button click, got ${afterSendClick}`);
    await evaluate(`window.__a11yMock.triggerPermission({
      toolCall: { title: "empty_options_tool", rawInput: {} },
      options: [],
    })`);
    await waitFor("window.__reirinCoreTest.state === 'permission'", sessionId);
    const emptyOptions = await evaluate(`(() => {
      const cards = document.querySelectorAll("section.row.permission");
      const card = cards[cards.length - 1];
      const title = card?.querySelector("strong");
      return {
        focusedIsTitle: document.activeElement === title,
        tabIndex: title?.tabIndex,
        labelledByMatches: card?.getAttribute("aria-labelledby") === title?.id,
        alertText: document.querySelector("#permission-alert").textContent,
      };
    })()`);
    expect(emptyOptions.focusedIsTitle, "expected empty-options permission prompt to focus title");
    expect(emptyOptions.tabIndex === -1, `expected title tabIndex=-1, got ${emptyOptions.tabIndex}`);
    expect(emptyOptions.labelledByMatches, "expected second permission card aria-labelledby to match unique title id");
    expect(emptyOptions.alertText.includes("empty_options_tool"), `expected #permission-alert to announce empty_options_tool, got ${JSON.stringify(emptyOptions.alertText)}`);

    await evaluate(`document.querySelector("#cancel").click()`);
    await waitFor("window.__reirinCoreTest.state === 'completed'", sessionId);
    const afterCancel = await evaluate(`({
      alertText: document.querySelector("#permission-alert").textContent,
      activeName: document.activeElement?.getAttribute("name") || null,
      pendingPermission: window.__reirinCoreTest.pendingPermission,
      stopReason: window.__reirinCoreTest.stopReason,
    })`);
    expect(afterCancel.alertText === "", `expected #permission-alert cleared after cancel, got ${JSON.stringify(afterCancel.alertText)}`);
    expect(afterCancel.activeName === "prompt", `expected focus returned to prompt input after cancel, got ${afterCancel.activeName}`);
    expect(afterCancel.pendingPermission === null, "expected pendingPermission cleared after cancel");
    expect(afterCancel.stopReason === "cancelled", `expected stopReason="cancelled", got ${afterCancel.stopReason}`);
    if (exceptions.length) throw new Error(exceptions.join("; "));
    console.log("browser core permission accessibility passed");
  } finally {
    events.set("Runtime.exceptionThrown", exceptionList.filter((entry) => entry !== onException));
    events.set("Fetch.requestPaused", fetchList.filter((entry) => entry !== onFetchPaused));
    await command("Target.closeTarget", { targetId });
  }
}
function expect(condition, message) {
  if (!condition) throw new Error(message);
}
function withTimeout(promise, message, timeoutMs) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(message)), timeoutMs);
    }),
  ]).finally(() => clearTimeout(timer));
}

try {
  await runCase("incremental stream", "transport=mock&autorun=say%20hello&chunk-delay=75&model=mock%3Achrome-model&mode=code", (result) => {
    const modelChunks = result.chunks.filter((chunk) => !chunk.startsWith("[context]"));
    expect(result.stopReason === "end_turn", `unexpected stop reason ${result.stopReason}`);
    expect(modelChunks.join("").trimEnd() === "hello world", `unexpected chunks ${JSON.stringify(result.chunks)}`);
    expect(modelChunks.filter((chunk) => chunk.trim()).length >= 2, "browser stream was buffered");
    expect(result.fetchCalls === 1, `expected one prompt fetch, got ${result.fetchCalls}`);
    expect(result.model === "mock:chrome-model", `unexpected model ${result.model}`);
    expect(JSON.stringify(result.api) === JSON.stringify(["checkpoint", "close", "prompt"]), `unexpected public API ${JSON.stringify(result.api)}`);
  });
  await runCase("stalled cancellation", "transport=stall&autorun=wait&cancel-after=50", (result) => {
    expect(result.stopReason === "cancelled", `unexpected stop reason ${result.stopReason}`);
    expect(result.fetchAborted, "browser fetch did not receive abort");
    expect(JSON.stringify(result.api) === JSON.stringify(["checkpoint", "close", "prompt"]), `unexpected public API ${JSON.stringify(result.api)}`);
  });
  await runCase("host tool and skill", "transport=mock&autorun=use%20the%20tool&host-tool=1&host-skill=1&model=mock%3Achrome-model", (result) => {
    expect(result.stopReason === "end_turn", `unexpected stop reason ${result.stopReason}`);
    expect(result.chunks.join("").trimEnd() === "tool done", `unexpected chunks ${JSON.stringify(result.chunks)}`);
    expect(result.fetchCalls === 2, `expected two prompt fetches, got ${result.fetchCalls}`);
    expect(result.toolAdvertised, "browser host tool was not advertised");
    expect(result.toolCalls === 1, `browser host tool ran ${result.toolCalls} times`);
    expect(result.toolResultSent, "browser host tool result did not reach the next model step");
    expect(result.skillSent, "browser host-provided skill instructions were omitted");
  });
  await runCase("unsupported UI", "force-unsupported=1", (result) => {
    expect(result.state === "unsupported", `unexpected state ${result.state}`);
  });
  await runPermissionAccessibilityCase();

  {
    const { targetId } = await command("Target.createTarget", { url: "about:blank" });
    const { sessionId } = await command("Target.attachToTarget", { targetId, flatten: true });
    try {
      await command("Runtime.enable", {}, sessionId);
      await command("Page.enable", {}, sessionId);
      await command("Emulation.setDeviceMetricsOverride", {
        width: 320,
        height: 568,
        deviceScaleFactor: 1,
        mobile: false,
      }, sessionId);
      await command("Page.navigate", { url: `http://127.0.0.1:${port}/sdk/index.html?force-unsupported=1` }, sessionId);
      await waitFor("window.__reirinCoreTest && window.__reirinCoreTest.state === 'unsupported'", sessionId);

      const layout = await command("Runtime.evaluate", {
        expression: `(() => {
          for (const el of document.querySelectorAll('#controls input, #controls select, form input, form button')) {
            el.disabled = false;
          }
          const mode = document.querySelector('#mode');
          if (!mode.options.length) {
            const opt = document.createElement('option');
            opt.value = 'code';
            opt.textContent = 'Code (default)';
            mode.append(opt);
          }
          const row = document.createElement('section');
          row.className = 'row event';
          row.innerHTML = '<time class="time">+0.100s</time><div class="kind">update.test</div><details><summary>details summary</summary><pre>{"ok":true}</pre></details>';
          document.querySelector('#timeline').append(row);

          const controls = document.querySelector('#controls');
          const form = document.querySelector('form');
          const rootStyle = getComputedStyle(document.documentElement);
          const inputStyle = getComputedStyle(document.querySelector('#model'));
          return {
            docScrollWidth: document.documentElement.scrollWidth,
            controlsOverflow: controls.scrollWidth - controls.clientWidth,
            formOverflow: form.scrollWidth - form.clientWidth,
            mutedToken: rootStyle.getPropertyValue('--muted').trim(),
            controlBorderColor: inputStyle.borderTopColor,
          };
        })()`,
        returnByValue: true,
      }, sessionId);
      if (layout.exceptionDetails) throw new Error(layout.exceptionDetails.text);
      const metrics = layout.result.value;
      expect(metrics.docScrollWidth <= 320, `expected document scrollWidth <= 320, got ${metrics.docScrollWidth}`);
      expect(metrics.controlsOverflow <= 0, `expected #controls overflow <= 0, got ${metrics.controlsOverflow}`);
      expect(metrics.formOverflow <= 0, `expected form overflow <= 0, got ${metrics.formOverflow}`);
      expect(metrics.mutedToken === "#8a8a8a", `unexpected --muted token ${metrics.mutedToken}`);
      expect(metrics.controlBorderColor === "rgb(102, 102, 102)", `unexpected control border color ${metrics.controlBorderColor}`);

      await command("Page.bringToFront", {}, sessionId);
      await command("Emulation.setFocusEmulationEnabled", { enabled: true }, sessionId);

      const seen = new Set();
      for (let i = 0; i < 10; i++) {
        await command("Input.dispatchKeyEvent", {
          type: "rawKeyDown",
          key: "Tab",
          code: "Tab",
          windowsVirtualKeyCode: 9,
        }, sessionId);
        await command("Input.dispatchKeyEvent", {
          type: "keyUp",
          key: "Tab",
          code: "Tab",
          windowsVirtualKeyCode: 9,
        }, sessionId);
        const focused = await command("Runtime.evaluate", {
          expression: `(() => {
            const el = document.activeElement;
            if (!el || el === document.body) return null;
            const style = getComputedStyle(el);
            return {
              tag: el.tagName.toLowerCase(),
              focusVisible: el.matches(':focus-visible'),
              outlineStyle: style.outlineStyle,
              outlineWidth: style.outlineWidth,
              outlineColor: style.outlineColor,
              outlineOffset: style.outlineOffset,
              borderTopColor: style.borderTopColor,
            };
          })()`,
          returnByValue: true,
        }, sessionId);
        if (focused.exceptionDetails) throw new Error(focused.exceptionDetails.text);
        const info = focused.result.value;
        if (!info) continue;
        if (["input", "select", "button", "summary"].includes(info.tag)) {
          expect(info.focusVisible, `expected :focus-visible on ${info.tag}`);
          expect(info.outlineStyle === "solid", `expected solid outline on ${info.tag}, got ${info.outlineStyle}`);
          expect(info.outlineWidth === "2px", `expected 2px outline on ${info.tag}, got ${info.outlineWidth}`);
          expect(info.outlineColor === "rgb(242, 242, 242)", `expected high-contrast outline color on ${info.tag}, got ${info.outlineColor}`);
          expect(info.outlineOffset === "2px", `expected 2px outline-offset on ${info.tag}, got ${info.outlineOffset}`);
          if (info.tag !== "summary") {
            expect(info.borderTopColor === "rgb(242, 242, 242)", `expected focused border color on ${info.tag}, got ${info.borderTopColor}`);
          }
          seen.add(info.tag);
        }
      }
      for (const tag of ["input", "select", "button", "summary"]) {
        expect(seen.has(tag), `Tab navigation did not reach ${tag}`);
      }
      console.log("browser core reflow and focus passed");
    } finally {
      await command("Target.closeTarget", { targetId });
    }
  }

  const { targetId } = await command("Target.createTarget", { url: "about:blank" });
  const { sessionId } = await command("Target.attachToTarget", { targetId, flatten: true });
  try {
    await command("Runtime.enable", {}, sessionId);
    await command("Page.enable", {}, sessionId);
    await command("Page.navigate", { url: `http://127.0.0.1:${port}/sdk/browser-test-terminal.html` }, sessionId);
    const result = await withTimeout(
      waitFor("window.__reirinBrowserTerminalTest && ['completed', 'failed'].includes(window.__reirinBrowserTerminalTest.state) && window.__reirinBrowserTerminalTest", sessionId),
      "browser terminal case timed out",
      15000,
    );
    expect(result.state === "completed", result.error || `unexpected terminal state ${result.state}`);
    expect(result.code === 0, `unexpected terminal exit code ${result.code}`);
    expect(result.output.includes("Type a request below to get started."), "browser terminal startup output missing");
    expect(result.inputTaskRanDuringStream, "browser terminal input task was blocked until the buffered stream finished");
    expect(result.draftRenderedDuringStream, "browser terminal input rendered only after the stream source closed");
    expect(result.activeClearFetchAborted, "active /clear did not abort the browser fetch");
    expect(result.activeClearSessionRendered, "active /clear did not render a fresh browser session");
    expect(result.activeClearFollowupFresh, "browser follow-up retained cancelled session history");
    expect(result.dataListeners === 0, `browser terminal leaked ${result.dataListeners} data listener(s)`);
    expect(result.resizeListeners === 0, `browser terminal leaked ${result.resizeListeners} resize listener(s)`);
    console.log("browser terminal startup and shutdown passed");
  } finally {
    await command("Target.closeTarget", { targetId });
  }
} finally {
  socket.close();
  await stopChrome(chrome);
  server.close();
}
