import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN } from "../evals/eval-helpers";
import {
  fakeProviderFinalText,
  fakeProviderSse,
  lastUserPrompt,
  parseChatRequest,
  startFakeProvider,
  type FakeProvider,
  type FakeProviderResponse,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const tmuxTest = test.skipIf(!tmuxAvailable());
const TIMEOUT = 60_000;

let session: TmuxSession | null = null;
let provider: FakeProvider | null = null;
let root: string | null = null;

afterEach(async () => {
  await session?.kill();
  session = null;
  provider?.stop();
  provider = null;
  if (root) rmSync(root, { recursive: true, force: true });
  root = null;
});

function prediction(nextPrompt: string) {
  return fakeProviderSse([
    { type: "text-delta", id: "prediction_1", delta: JSON.stringify({ next_prompt: nextPrompt }) },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 5 }, outputTokens: { total: 3 } } },
  ]);
}

/** A provider reply that also resolves `seen` with the request body when it is served. */
function observed(response: () => Response | Promise<Response>) {
  let resolve!: (body: string) => void;
  const seen = new Promise<string>((done) => { resolve = done; });
  const reply: FakeProviderResponse = (body) => {
    resolve(body);
    return response();
  };
  return { reply, seen };
}

async function start(predictions: FakeProviderResponse[], replies: FakeProviderResponse[]): Promise<{ session: TmuxSession; stderr: string }> {
  root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-prompt-completion-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".reirin"), { recursive: true });
  mkdirSync(workspace);
  const stderr = join(root, "stderr.log");
  writeFileSync(stderr, "");
  provider = startFakeProvider(replies, { completionResponses: predictions });
  session = await TmuxSession.create({
    cmd: REIRIN_BIN,
    cwd: workspace,
    env: provider.env(home),
    width: 100,
    height: 30,
    stderrPath: stderr,
  });
  await session.waitForComposer(TIMEOUT);
  return { session, stderr };
}

function predictionPrompt(body: string): string {
  return JSON.stringify(parseChatRequest(body).messages);
}

tmuxTest("typing alone never requests a prediction; Ctrl+R does, and Tab accepts it", async () => {
  const asked = observed(() => prediction("fix the failing parser test"));
  const agent = observed(() => fakeProviderFinalText("reply 1"));
  const { session, stderr } = await start([asked.reply], [agent.reply]);
  await session.sendLiteral("fix");
  await session.waitForText("fix", 15_000);
  expect(provider!.completionRequests).toHaveLength(0);

  await session.sendKeys("C-r");
  // The request uses the planner's next_prompt rule plus the typed draft, without tools.
  const body = await asked.seen;
  expect(predictionPrompt(body)).toContain("next_prompt");
  expect(predictionPrompt(body)).toContain("must begin with exactly this text");
  expect(predictionPrompt(body)).toContain("fix");
  expect(JSON.parse(body).tools ?? []).toHaveLength(0);
  await session.waitForText("fix the failing parser test", 15_000);

  await session.sendKeys("Tab");
  await session.sendKeys("Enter");
  expect(lastUserPrompt(await agent.seen)).toBe("fix the failing parser test");
  await session.waitForText("reply 1", 15_000);
  expect(provider!.completionRequests).toHaveLength(1);
  expect(readFileSync(stderr, "utf8")).toBe("");
}, TIMEOUT);

tmuxTest("Enter sends only the typed draft while a prediction is showing", async () => {
  const agent = observed(() => fakeProviderFinalText("reply 1"));
  const { session, stderr } = await start([prediction("commit the change and push it")], [agent.reply]);
  await session.sendLiteral("commit the change");
  await session.sendKeys("C-r");
  await session.waitForText("commit the change and push it", 15_000);
  await session.sendKeys("Enter");
  expect(lastUserPrompt(await agent.seen)).toBe("commit the change");
  expect(readFileSync(stderr, "utf8")).toBe("");
}, TIMEOUT);

tmuxTest("a prediction for an older draft is never shown", async () => {
  let release!: (response: Response) => void;
  const stale = observed(() => new Promise<Response>((done) => { release = done; }));
  const fresh = observed(() => prediction("rename x now"));
  const { session } = await start([stale.reply, fresh.reply], []);
  await session.sendLiteral("rename");
  await session.sendKeys("C-r");
  await stale.seen;
  // Typing while the request is in flight makes its answer stale.
  await session.sendLiteral(" x");
  release(prediction("rename the helper"));
  await session.sendKeys("C-r");
  expect(predictionPrompt(await fresh.seen)).toContain("rename x");
  await session.waitForText("rename x now", 15_000);
  expect(await session.capturePane()).not.toContain("the helper");
}, TIMEOUT);
