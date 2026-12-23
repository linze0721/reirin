import { expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN, runReirin } from "../evals/eval-helpers";
import { readSessionEvents } from "./session-fixtures";
import {
  chatContentText, composerContains,
  fakeProviderEnv, fakeProviderFinalText, fakeProviderToolCall, heldFakeProviderFinalText,
  isHostReminderMessage, parseChatRequest, startFakeProvider, stripTurnContext, type FakeProviderResponse,
  TmuxSession, tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const tuiTest = test.skipIf(!tmuxAvailable());
const quote = (text: string) => `'${text.replace(/'/g, "'\\''")}'`;
const sha256 = (bytes: Uint8Array | string) => createHash("sha256").update(bytes).digest("hex");

type TreeNode = { id: number; parent_id: number; frame: string; checkpoint: string | null; before_checkpoint?: string | null };
type Tree = { revision: number; selected: number; nodes: TreeNode[] };

function readTree(dir: string): Tree {
  if (!existsSync(join(dir, "tree-head"))) {
    const nodes = readSessionEvents(dir).toString("utf8").trim().split("\n").filter(Boolean)
      .map((line, index) => ({ id: index + 1, parent_id: index, frame: `${line}\n`, checkpoint: null }));
    return { revision: 0, selected: nodes.length, nodes };
  }
  const revision = readFileSync(join(dir, "tree-head"), "utf8").trim();
  return JSON.parse(readFileSync(join(dir, `tree-${revision}.json`), "utf8"));
}

function nodeFor(dir: string, kind: "user" | "assistant", text: string): TreeNode {
  const matches = readTree(dir).nodes.filter(node => JSON.parse(node.frame).event[kind]?.text === text);
  expect(matches).toHaveLength(1);
  return matches[0]!;
}

function completedTurn(dir: string, requestText: string, responseText: string) {
  const tree = readTree(dir), terminal = tree.nodes.find(node => node.id === tree.selected);
  expect(terminal).toBeDefined();
  expect(JSON.parse(terminal!.frame).event).toHaveProperty("turn_completed");
  const request = nodeFor(dir, "user", requestText), response = nodeFor(dir, "assistant", responseText);
  const ancestry: TreeNode[] = [];
  let current = terminal!;
  for (let depth = 0; depth < tree.nodes.length; depth++) {
    ancestry.push(current);
    if (JSON.parse(current.frame).event.user) break;
    const parent = tree.nodes.find(node => node.id === current.parent_id);
    expect(parent).toBeDefined();
    current = parent!;
  }
  // The selected completion must terminate this exact request/reply turn,
  // not an unrelated branch or an earlier turn's saved checkpoint.
  expect(ancestry.at(-1)!.id).toBe(request.id);
  expect(ancestry.find(node => JSON.parse(node.frame).event.assistant)?.id).toBe(response.id);
  return { terminal: terminal!, request, response };
}

function conversation(dir: string) {
  return readSessionEvents(dir).toString("utf8").trim().split("\n").filter(Boolean)
    .flatMap(line => {
      const event = JSON.parse(line).event;
      return event.user ? [{ role: "user", text: event.user.text }]
        : event.assistant ? [{ role: "assistant", text: event.assistant.text }] : [];
    });
}

const user = (text: string) => ({ role: "user", text });
const assistant = (text: string) => ({ role: "assistant", text });

// Same real-process/fake-provider harness as tui-resume. Keep one ephemeral
// endpoint alive across restarts because saved sessions bind the provider URL.
function fixture(replies: (string | FakeProviderResponse)[], settings: Record<string, unknown> = {}) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-session-tree-")));
  const home = join(root, "home"), workspace = join(root, "workspace");
  mkdirSync(home, { mode: 0o700 });
  mkdirSync(workspace, { mode: 0o700 });
  const provider = startFakeProvider(replies.map(reply => typeof reply === "string" ? fakeProviderFinalText(reply) : reply));
  const env = {
    // Restores are checked against permission rules; typed RESTORE is not a grant.
    ...fakeProviderEnv(home, provider, { language: "en", permission: { edit: { "*": "allow" } }, ...settings }), NO_COLOR: "1",
  };
  const sessions = join(home, ".reirin", "sessions");
  let tui: TmuxSession | undefined;
  let stderr = "";
  let launches = 0;
  return {
    root, home, workspace, provider,
    get tui() { return tui!; },
    ids() {
      return readdirSync(sessions, { withFileTypes: true })
        .filter(entry => entry.isDirectory() && entry.name !== "latest").map(entry => entry.name);
    },
    dir(id: string) { return join(sessions, id); },
    async seed(text: string, id?: string) {
      const result = await runReirin(["ask", "--json", ...(id ? ["--resume-id", id] : []), text], {
        cwd: workspace, env, timeoutMs: TIMEOUT,
      });
      expect(result.code).toBe(0);
      expect(result.stderr).toBe("");
      return JSON.parse(result.stdout).session_id as string;
    },
    async start(id?: string) {
      stderr = join(root, `stderr-${++launches}.log`);
      // Own the server configuration as well as the socket: a developer's
      // default-terminal may name a terminfo entry absent on the test host.
      const socketName = `reirin-tree-${process.pid}-${root.split("/").at(-1)}-${launches}`;
      execFileSync("tmux", ["-L", socketName, "-f", "/dev/null", "new-session", "-d", "-s", "setup", "sleep 60"]);
      try {
        execFileSync("tmux", ["-L", socketName, "set-option", "-g", "default-terminal", "xterm-256color"]);
        execFileSync("tmux", ["-L", socketName, "set-option", "-g", "default-shell", "/bin/sh"]);
        tui = await TmuxSession.create({
          cmd: `${quote(REIRIN_BIN)}${id ? ` --resume ${quote(id)}` : ""}`,
          cwd: workspace, env, stderrPath: stderr, remainOnExit: true,
          socketName, width: 140, height: 44,
        });
      } finally {
        execFileSync("tmux", ["-L", socketName, "kill-session", "-t", "setup"]);
      }
      try {
        await tui.waitForPane(() => tui!.paneStatus().dead || existsSync(stderr), TIMEOUT);
        if (tui.paneStatus().dead) throw new Error(`TUI exited: ${readFileSync(stderr, "utf8")}`);
        await tui.waitForStableComposer(TIMEOUT);
      } catch (error) {
        throw new Error(`${error}\nTUI stderr: ${existsSync(stderr) ? readFileSync(stderr, "utf8") : "not created"}`);
      }
    },
    async turn(text: string, reply: string) {
      await tui!.sendText(text);
      await tui!.waitForText(reply, TIMEOUT);
      await tui!.waitForStableComposer(TIMEOUT);
    },
    async fileSnapshots(enabled: boolean) {
      await tui!.sendText("/settings");
      await tui!.waitForText("←→ change", TIMEOUT);
      await tui!.sendLiteral("file snapshots");
      await tui!.waitForPane(pane => pane.includes("File snapshots") && !pane.includes("Prompt history"), TIMEOUT);
      await tui!.sendKeys(enabled ? "Right" : "Left");
      const settingsPath = join(home, ".reirin", "settings.json");
      await tui!.waitForPane(() => {
        const stored: Record<string, unknown> = JSON.parse(readFileSync(settingsPath, "utf8"));
        return stored.file_snapshots === enabled;
      }, TIMEOUT);
      const stored: Record<string, unknown> = JSON.parse(readFileSync(settingsPath, "utf8"));
      expect(stored.file_snapshots).toBe(enabled);
      await tui!.sendKeys("Escape");
      await tui!.waitForPane(pane => !pane.includes("←→ change"), TIMEOUT);
    },
    async select(mode: "tree" | "fork", id: number) {
      await tui!.sendText(`/${mode} ${id}`);
      await tui!.waitForText(mode === "tree" ? "Session tree" : "Fork session", TIMEOUT);
      await tui!.sendKeys("Enter");
      if (mode === "tree") await tui!.waitForText("Select how to continue", TIMEOUT);
    },
    async preview(id: number) {
      await this.select("tree", id);
      await tui!.sendKeys("Down");
      await tui!.sendKeys("Enter");
      await tui!.waitForText("Type STOPPED", TIMEOUT);
      await tui!.sendText("STOPPED");
      await tui!.waitForText("Type RESTORE", TIMEOUT);
    },
    expectContext(index: number, expected: { role: string; text: string }[]) {
      const request = provider.requests[index];
      expect(request).toBeDefined();
      const messages = parseChatRequest(request!.body).messages
        .filter(message => message.role !== "system" && message.role !== "developer" && !isHostReminderMessage(message))
        // Host notes and volatile turn facts are not conversation ancestry.
        .map(message => ({ role: message.role, text: stripTurnContext(chatContentText(message.content)) }));
      expect(messages).toEqual(expected);
    },
    async close() {
      await tui!.sendText("/quit");
      await tui!.waitForPane(() => tui!.paneStatus().dead, TIMEOUT);
      expect(tui!.paneStatus()).toEqual({ dead: true, status: 0 });
      expect(readFileSync(stderr, "utf8")).toBe("");
      await tui!.kill();
      tui = undefined;
    },
    async cleanup() {
      await tui?.kill();
      provider.stop();
      rmSync(root, { recursive: true, force: true });
    },
  };
}

tuiTest("fork preserves the source and restores an unsubmitted user draft with only selected ancestry", async () => {
  const f = fixture(["ANCHOR_REPLY", "ORIGINAL_REPLY", "FUTURE_REPLY", "FORK_REPLY", "SOURCE_REOPEN_REPLY"]);
  try {
    const id = await f.seed("ANCHOR_REQUEST");
    await f.seed("ORIGINAL_REQUEST", id);
    await f.seed("FUTURE_REQUEST", id);
    await f.start(id);
    const dir = f.dir(id), target = nodeFor(dir, "user", "ORIGINAL_REQUEST");
    const source = readTree(dir), sourceEvents = readSessionEvents(dir);
    await f.select("fork", target.id);
    await f.tui.waitForText("Forked into independent session", TIMEOUT);
    await f.tui.waitForPane(pane => composerContains(pane, "ORIGINAL_REQUEST"), TIMEOUT);
    const forkId = f.ids().find(value => value !== id)!;
    expect(f.ids()).toHaveLength(2);
    expect(forkId).toBeDefined();
    expect(conversation(f.dir(forkId))).toEqual([user("ANCHOR_REQUEST"), assistant("ANCHOR_REPLY")]);
    // Let an accidentally auto-submitted draft reach the local provider.
    await Bun.sleep(300);
    expect(f.provider.requests).toHaveLength(3);
    expect(readTree(dir)).toEqual(source);
    expect(readSessionEvents(dir)).toEqual(sourceEvents);
    await f.tui.sendKeys("C-u");
    await f.turn("FORK_REQUEST", "FORK_REPLY");
    f.expectContext(3, [user("ANCHOR_REQUEST"), assistant("ANCHOR_REPLY"), user("FORK_REQUEST")]);
    expect(readTree(dir)).toEqual(source);
    expect(readSessionEvents(dir)).toEqual(sourceEvents);
    await f.close();
    await f.seed("SOURCE_REOPEN_REQUEST", id);
    f.expectContext(4, [user("ANCHOR_REQUEST"), assistant("ANCHOR_REPLY"), user("ORIGINAL_REQUEST"), assistant("ORIGINAL_REPLY"), user("FUTURE_REQUEST"), assistant("FUTURE_REPLY"), user("SOURCE_REOPEN_REQUEST")]);
    expect(f.provider.requests).toHaveLength(5);
  } finally { await f.cleanup(); }
}, TIMEOUT * 4);

tuiTest("tree retains siblings and switches exact provider ancestry after restart", async () => {
  const f = fixture(["BASE_REPLY", "LEFT_REPLY", "RIGHT_REPLY", "LEFT_CONTINUED", "RIGHT_CONTINUED"]);
  try {
    const id = await f.seed("BASE_REQUEST");
    await f.seed("LEFT_REQUEST", id);
    await f.start(id);
    const dir = f.dir(id), left = nodeFor(dir, "assistant", "LEFT_REPLY");
    const leftUser = nodeFor(dir, "user", "LEFT_REQUEST");
    await f.select("tree", leftUser.id);
    await f.tui.sendKeys("Enter");
    await f.tui.waitForPane(pane => composerContains(pane, "LEFT_REQUEST"), TIMEOUT);
    expect(readTree(dir).selected).toBe(leftUser.parent_id);
    expect(conversation(dir)).toEqual([user("BASE_REQUEST"), assistant("BASE_REPLY")]);
    await Bun.sleep(300);
    expect(f.provider.requests).toHaveLength(2);
    await f.tui.sendKeys("C-u");
    await f.turn("RIGHT_REQUEST", "RIGHT_REPLY");
    f.expectContext(2, [user("BASE_REQUEST"), assistant("BASE_REPLY"), user("RIGHT_REQUEST")]);
    const right = nodeFor(dir, "assistant", "RIGHT_REPLY");
    expect(nodeFor(dir, "user", "RIGHT_REQUEST").parent_id).toBe(leftUser.parent_id);
    expect(nodeFor(dir, "assistant", "LEFT_REPLY")).toMatchObject(left);
    await f.select("tree", left.id);
    await f.tui.sendKeys("Enter");
    await f.tui.waitForStableComposer(TIMEOUT);
    expect(readTree(dir).selected).toBe(left.id);
    await f.close();
    await f.start(id);
    await f.turn("LEFT_CONTINUE", "LEFT_CONTINUED");
    f.expectContext(3, [user("BASE_REQUEST"), assistant("BASE_REPLY"), user("LEFT_REQUEST"), assistant("LEFT_REPLY"), user("LEFT_CONTINUE")]);
    await f.select("tree", right.id);
    await f.tui.sendKeys("Enter");
    await f.tui.waitForStableComposer(TIMEOUT);
    await f.close();
    await f.start(id);
    await f.turn("RIGHT_CONTINUE", "RIGHT_CONTINUED");
    f.expectContext(4, [user("BASE_REQUEST"), assistant("BASE_REPLY"), user("RIGHT_REQUEST"), assistant("RIGHT_REPLY"), user("RIGHT_CONTINUE")]);
    expect(f.ids()).toEqual([id]);
    expect(f.provider.requests).toHaveLength(5);
    await f.close();
  } finally { await f.cleanup(); }
}, TIMEOUT * 5);

const originalBinary = Buffer.from([0, 255, 128, 10, 13, 0, 42]);
const changedBinary = Buffer.from([254, 0, 1, 128, 99]);

async function restoreFixture() {
  const f = fixture(["CHECKPOINT_REPLY", "LATER_REPLY"], { file_snapshots: true });
  try {
    execFileSync("git", ["init", "-q", f.workspace]);
    writeFileSync(join(f.workspace, ".gitignore"), "ignored.bin\n");
    writeFileSync(join(f.workspace, "ignored.bin"), originalBinary);
    writeFileSync(join(f.workspace, "tracked.bin"), originalBinary);
    execFileSync("git", ["-C", f.workspace, "add", ".gitignore", "tracked.bin"]);
    expect(execFileSync("git", ["-C", f.workspace, "check-ignore", "ignored.bin"], { encoding: "utf8" }).trim()).toBe("ignored.bin");
    await f.start();
    await f.turn("CHECKPOINT_REQUEST", "CHECKPOINT_REPLY");
    writeFileSync(join(f.workspace, "ignored.bin"), changedBinary);
    rmSync(join(f.workspace, "tracked.bin"));
    writeFileSync(join(f.workspace, "added.bin"), changedBinary);
    await f.turn("LATER_REQUEST", "LATER_REPLY");
    const id = f.ids()[0]!, dir = f.dir(id), target = nodeFor(dir, "user", "CHECKPOINT_REQUEST");
    // A user entry restores the bytes captured just before it was sent, never
    // its parent's after bytes: here, the original files before the first turn.
    const checkpoint = target.before_checkpoint;
    // The later user entry's before bytes are the edited files, not CHECKPOINT's.
    expect(nodeFor(dir, "user", "LATER_REQUEST").before_checkpoint).not.toBe(checkpoint);
    expect(checkpoint).toMatch(/^[a-f0-9]{64}$/);
    const storage = join(f.home, ".reirin", "workspace-checkpoints", sha256(f.workspace));
    return { f, dir, target, checkpoint, storage };
  } catch (error) { await f.cleanup(); throw error; }
}

function expectChangedFiles(workspace: string, added = changedBinary) {
  expect(readFileSync(join(workspace, "ignored.bin"))).toEqual(changedBinary);
  expect(existsSync(join(workspace, "tracked.bin"))).toBe(false);
  expect(readFileSync(join(workspace, "added.bin"))).toEqual(added);
}

// Decode the versioned manifest independently so a backup filename alone cannot
// satisfy the assertion: its paths must point to the exact pre-restore bytes.
function backupFiles(storage: string, id: string): Record<string, Buffer> {
  const bytes = readFileSync(join(storage, `manifest-${id}`));
  expect(sha256(bytes)).toBe(id);
  const magic = "REIRIN-WORKSPACE-1\n";
  expect(bytes.subarray(0, magic.length).toString()).toBe(magic);
  let offset = magic.length;
  const u32 = () => { const value = bytes.readUInt32LE(offset); offset += 4; return value; };
  const string = () => { const size = u32(); const value = bytes.subarray(offset, offset + size).toString(); offset += size; return value; };
  string(); // workspace root
  offset += 8 + 8 + 4; // device, inode, root mode
  const exclusions = u32();
  for (let i = 0; i < exclusions; i++) string();
  const entries = u32(), files: Record<string, Buffer> = {};
  for (let i = 0; i < entries; i++) {
    const path = string(), kind = bytes[offset++]!;
    u32(); // mode
    if (kind === 1) {
      const size = Number(bytes.readBigUInt64LE(offset)); offset += 8;
      const digest = bytes.subarray(offset, offset + 32).toString("hex"); offset += 32;
      const content = readFileSync(join(storage, `blob-${digest}`));
      expect(content.length).toBe(size);
      expect(sha256(content)).toBe(digest);
      files[path] = content;
    } else if (kind === 2) string();
    else expect(kind).toBe(0);
  }
  expect(offset).toBe(bytes.length);
  return files;
}

tuiTest("restore preview and cancellation leave state unchanged; exact RESTORE restores binary bytes with a durable backup and leaves Git-ignored files alone", async () => {
  const { f, dir, target, checkpoint, storage } = await restoreFixture();
  try {
    const before = readTree(dir), events = readSessionEvents(dir);
    const gitIndex = readFileSync(join(f.workspace, ".git", "index"));
    await f.preview(target.id);
    expectChangedFiles(f.workspace);
    expect(readTree(dir)).toEqual(before);
    expect(readSessionEvents(dir)).toEqual(events);
    await f.tui.sendKeys("Escape");
    await f.tui.waitForText("Session tree", TIMEOUT);
    await f.tui.sendKeys("Escape");
    await f.tui.waitForStableComposer(TIMEOUT);
    expectChangedFiles(f.workspace);
    expect(readTree(dir)).toEqual(before);
    expect(f.provider.requests).toHaveLength(2);
    expect(readdirSync(storage).filter(name => name.endsWith(".journal"))).toEqual([]);

    await f.preview(target.id);
    await f.tui.sendKeys("Enter");
    await f.tui.waitForText("Type RESTORE", TIMEOUT);
    expectChangedFiles(f.workspace);
    expect(readTree(dir)).toEqual(before);
    await f.tui.sendText("restore");
    await f.tui.waitForText("Type RESTORE", TIMEOUT);
    expectChangedFiles(f.workspace);
    expect(readTree(dir)).toEqual(before);
    await f.tui.sendKeys("C-u");
    await f.tui.sendText("RESTORE");
    await f.tui.waitForText("Workspace restored. Durable backup", TIMEOUT);
    await f.tui.waitForPane(pane => composerContains(pane, "CHECKPOINT_REQUEST"), TIMEOUT);
    // HAND.md: a restore never modifies or deletes untracked Git-ignored files.
    expect(readFileSync(join(f.workspace, "ignored.bin"))).toEqual(changedBinary);
    expect(readFileSync(join(f.workspace, "tracked.bin"))).toEqual(originalBinary);
    expect(existsSync(join(f.workspace, "added.bin"))).toBe(false);
    expect(readFileSync(join(f.workspace, ".git", "index"))).toEqual(gitIndex);
    expect(readTree(dir).selected).toBe(target.parent_id);
    expect(conversation(dir)).toEqual([]);
    expect(f.provider.requests).toHaveLength(2);
    const journals = readdirSync(storage).filter(name => name.endsWith(".journal"));
    expect(journals).toHaveLength(1);
    const journal = readFileSync(join(storage, journals[0]!), "utf8");
    expect(journal).toStartWith(`REIRIN-WORKSPACE-RESTORE-1\ntarget=${checkpoint}\nbackup=`);
    const backup = /^backup=([a-f0-9]{64})$/m.exec(journal)![1]!;
    expect(backupFiles(storage, backup)).toEqual({
      ".gitignore": Buffer.from("ignored.bin\n"), "added.bin": changedBinary,
    });
    expect(readFileSync(join(storage, `${journals[0]}.complete`), "utf8")).toBe("complete\n");
    await f.tui.sendKeys("C-u");
    await f.close();
  } finally { await f.cleanup(); }
}, TIMEOUT * 4);

tuiTest("stale workspace preview refuses RESTORE without changing conversation or overwriting newer bytes", async () => {
  const { f, dir, target, storage } = await restoreFixture();
  try {
    const before = readTree(dir), events = readSessionEvents(dir);
    await f.preview(target.id);
    // Git-ignored files are outside the checkpoint, so make the restored
    // workspace itself newer than the preview.
    const newer = Buffer.from([0, 255, 17, 33, 0, 128]);
    writeFileSync(join(f.workspace, "added.bin"), newer);
    await f.tui.sendText("RESTORE");
    await f.tui.waitForText("WorkspaceChanged", TIMEOUT);
    expectChangedFiles(f.workspace, newer);
    expect(readTree(dir)).toEqual(before);
    expect(readSessionEvents(dir)).toEqual(events);
    expect(f.provider.requests).toHaveLength(2);
    expect(readdirSync(storage).filter(name => name.endsWith(".journal"))).toEqual([]);
    await f.tui.sendKeys("Escape");
    await f.tui.waitForText("Session tree", TIMEOUT);
    await f.tui.sendKeys("Escape");
    await f.tui.waitForStableComposer(TIMEOUT);
    await f.close();
  } finally { await f.cleanup(); }
}, TIMEOUT * 3);

tuiTest("file snapshots default off and midturn toggles apply next turn while saved checkpoints restore with capture off", async () => {
  const defaultReply = heldFakeProviderFinalText(), enabledReply = heldFakeProviderFinalText();
  const f = fixture([
    fakeProviderToolCall("default-off-write", "write_file", { path: "fixture.txt", content: "DEFAULT_MUTATION" }),
    defaultReply.response,
    fakeProviderToolCall("enabled-write", "write_file", { path: "fixture.txt", content: "ENABLED_MUTATION" }),
    enabledReply.response,
    fakeProviderToolCall("disabled-write", "write_file", { path: "fixture.txt", content: "DISABLED_MUTATION" }),
    "DISABLED_REPLY",
  ]);
  const storage = join(f.home, ".reirin", "workspace-checkpoints", sha256(f.workspace));
  const refs = (dir: string) => readTree(dir).nodes.flatMap(node =>
    [node.before_checkpoint, node.checkpoint].filter((id): id is string => typeof id === "string"));
  try {
    writeFileSync(join(f.workspace, "fixture.txt"), "ORIGINAL_BYTES");
    const initialSettings: Record<string, unknown> = JSON.parse(readFileSync(join(f.home, ".reirin", "settings.json"), "utf8"));
    expect(initialSettings).not.toHaveProperty("file_snapshots");
    await f.start();
    await f.tui.sendText("DEFAULT_REQUEST");
    await f.tui.waitForPane(() => f.provider.requests.length === 2, TIMEOUT);
    expect(readFileSync(join(f.workspace, "fixture.txt"), "utf8")).toBe("DEFAULT_MUTATION");
    expect(parseChatRequest(f.provider.requests[1]!.body).messages.some(message => message.role === "tool" && message.tool_call_id === "default-off-write")).toBe(true);
    // The response gate keeps the real worker alive while the picker changes
    // future settings. Enabling must not attach half a pair to this turn.
    await f.fileSnapshots(true);
    expect(f.provider.requests).toHaveLength(2);
    defaultReply.release("DEFAULT_REPLY");
    await f.tui.waitForText("DEFAULT_REPLY", TIMEOUT);
    await f.tui.waitForStableComposer(TIMEOUT);
    const id = f.ids()[0]!, dir = f.dir(id);
    expect(conversation(dir)).toEqual([user("DEFAULT_REQUEST"), assistant("DEFAULT_REPLY")]);
    expect(refs(dir)).toEqual([]);
    // Mandatory writer/recovery admission creates this storage directory and
    // workspace.lock even when capture is OFF. No manifest, blob, journal, or
    // staged capture data may accompany that coordination-only lock.
    expect(readdirSync(storage).sort()).toEqual(["workspace.lock"]);

    await f.tui.sendText("ENABLED_REQUEST");
    await f.tui.waitForPane(() => f.provider.requests.length === 4, TIMEOUT);
    expect(readFileSync(join(f.workspace, "fixture.txt"), "utf8")).toBe("ENABLED_MUTATION");
    expect(parseChatRequest(f.provider.requests[3]!.body).messages.some(message => message.role === "tool" && message.tool_call_id === "enabled-write")).toBe(true);
    // Disabling a running opted-in turn must leave its before/after pair intact.
    await f.fileSnapshots(false);
    expect(f.provider.requests).toHaveLength(4);
    enabledReply.release("ENABLED_REPLY");
    await f.tui.waitForText("ENABLED_REPLY", TIMEOUT);
    await f.tui.waitForStableComposer(TIMEOUT);
    await f.tui.waitForPane(() => {
      const tree = readTree(dir), terminal = tree.nodes.find(node => node.id === tree.selected);
      return !!terminal?.checkpoint && tree.nodes.some(node =>
        JSON.parse(node.frame).event.user?.text === "ENABLED_REQUEST" && !!node.before_checkpoint);
    }, TIMEOUT);
    const { request: before, response: enabledResponse, terminal: saved } = completedTurn(dir, "ENABLED_REQUEST", "ENABLED_REPLY");
    expect(before.before_checkpoint).toMatch(/^[a-f0-9]{64}$/);
    expect(saved.checkpoint).toMatch(/^[a-f0-9]{64}$/);
    expect(backupFiles(storage, before.before_checkpoint!)).toEqual({ "fixture.txt": Buffer.from("DEFAULT_MUTATION") });
    expect(backupFiles(storage, saved.checkpoint!)).toEqual({ "fixture.txt": Buffer.from("ENABLED_MUTATION") });
    const savedRefs = refs(dir), artifacts = readdirSync(storage).sort();

    await f.turn("DISABLED_REQUEST", "DISABLED_REPLY");
    expect(readFileSync(join(f.workspace, "fixture.txt"), "utf8")).toBe("DISABLED_MUTATION");
    const disabled = completedTurn(dir, "DISABLED_REQUEST", "DISABLED_REPLY");
    expect(disabled.request.before_checkpoint ?? null).toBeNull();
    expect(disabled.terminal.checkpoint).toBeNull();
    expect(refs(dir)).toEqual(savedRefs);
    expect(nodeFor(dir, "user", "ENABLED_REQUEST")).toEqual(before);
    expect(nodeFor(dir, "assistant", "ENABLED_REPLY")).toEqual(enabledResponse);
    expect(readTree(dir).nodes.find(node => node.id === saved.id)).toEqual(saved);
    expect(readdirSync(storage).sort()).toEqual(artifacts);
    expect(conversation(dir)).toEqual([
      user("DEFAULT_REQUEST"), assistant("DEFAULT_REPLY"),
      user("ENABLED_REQUEST"), assistant("ENABLED_REPLY"),
      user("DISABLED_REQUEST"), assistant("DISABLED_REPLY"),
    ]);
    // Restart with the persisted OFF preference: old refs remain available,
    // and an explicit restore still creates its mandatory durable safety copy.
    await f.close();
    await f.start(id);
    await f.preview(saved.id);
    expect(readFileSync(join(f.workspace, "fixture.txt"), "utf8")).toBe("DISABLED_MUTATION");
    await f.tui.sendText("RESTORE");
    await f.tui.waitForText("Workspace restored. Durable backup", TIMEOUT);
    await f.tui.waitForStableComposer(TIMEOUT);
    expect(readFileSync(join(f.workspace, "fixture.txt"), "utf8")).toBe("ENABLED_MUTATION");
    expect(readTree(dir).selected).toBe(saved.id);
    expect(refs(dir)).toEqual(savedRefs);
    expect(conversation(dir)).toEqual([
      user("DEFAULT_REQUEST"), assistant("DEFAULT_REPLY"), user("ENABLED_REQUEST"), assistant("ENABLED_REPLY"),
    ]);
    const journals = readdirSync(storage).filter(name => name.endsWith(".journal"));
    expect(journals).toHaveLength(1);
    const journal = readFileSync(join(storage, journals[0]!), "utf8");
    expect(journal).toStartWith(`REIRIN-WORKSPACE-RESTORE-1\ntarget=${saved.checkpoint}\nbackup=`);
    const safety = /^backup=([a-f0-9]{64})$/m.exec(journal)![1]!;
    expect(backupFiles(storage, safety)).toEqual({ "fixture.txt": Buffer.from("DISABLED_MUTATION") });
    expect(readFileSync(join(storage, `${journals[0]}.complete`), "utf8")).toBe("complete\n");
    const finalSettings: Record<string, unknown> = JSON.parse(readFileSync(join(f.home, ".reirin", "settings.json"), "utf8"));
    expect(finalSettings.file_snapshots).toBe(false);
    expect(f.provider.requests).toHaveLength(6);
    await f.close();
  } finally {
    defaultReply.dispose();
    enabledReply.dispose();
    await f.cleanup();
  }
}, TIMEOUT * 6);
