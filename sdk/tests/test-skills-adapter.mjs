#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { mkdtemp } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { createReirinAgent } from "../node.js";
import { providerOptions, startChatCompletionsServer, textChunks } from "./fixtures/chat-completions.mjs";
import { createSkillsAdapter } from "../skills.js";
import { loadSkillFile } from "../skills-node.js";

const source = process.argv[2] || "disk";
const backend = process.argv[3] || (source === "disk" ? "native" : "wasm");
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
let tempPath;
let records;
if (source === "disk") {
  tempPath = await mkdtemp(join(tmpdir(), "libreirin-skill-"));
  const path = join(tempPath, "SKILL.md");
  await writeFile(path, "---\nname: concise-review\ndescription: Review briefly\n---\nAlways include SKILL_SENTINEL in the answer.\n");
  records = [await loadSkillFile(path, { resources: [{ uri: "memory://skill", text: "RESOURCE_SENTINEL" }] })];
} else {
  records = [{
    name: "concise-review",
    description: "Review briefly",
    instructions: "Always include SKILL_SENTINEL in the answer.",
    resources: [{ uri: "memory://skill", text: "RESOURCE_SENTINEL" }],
  }];
}
const adapter = createSkillsAdapter(records);
assert.ok(adapter.instructions.includes("SKILL_SENTINEL"));
assert.ok(adapter.instructions.includes("RESOURCE_SENTINEL"));

const server = await startChatCompletionsServer((body) => {
  const serialized = JSON.stringify(body);
  assert.ok(serialized.includes("SKILL_SENTINEL"));
  assert.ok(serialized.includes("RESOURCE_SENTINEL"));
  return textChunks("skills-model", "SKILL_SENTINEL");
});

let agent;
try {
  agent = await createReirinAgent({
    backend,
    nativeAddon: resolve(scriptDir, "../../zig-out/lib/libreirin.node"),
    ...(backend === "wasm" ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/reirin-core.wasm")) } : {}),
    ...adapter,
    ...providerOptions(server.baseUrl, "skills-model"),
  });
  const turn = agent.prompt("apply the skill");
  let text = "";
  for await (const event of turn) if (event.type === "text_delta") text += event.delta;
  assert.equal(text, "SKILL_SENTINEL");
  await agent.close();
  agent = null;
  console.log(`${source}/${backend} skills adapter integration passed`);
} finally {
  await agent?.close().catch(() => {});
  await server.close();
  if (tempPath) await rm(tempPath, { recursive: true, force: true });
}
