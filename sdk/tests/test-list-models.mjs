#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { listModels as listBrowserModels } from "../browser.js";
import { listModels as listNodeModels } from "../node.js";

const chat = { protocol: "openai-chat-completions", base_url: "https://provider.test/v1/", auth: { type: "bearer", env: "CATALOG_KEY" } };
const credentials = { CATALOG_KEY: "catalog-key" };

for (const [surface, listModels] of [["node", listNodeModels], ["browser", listBrowserModels]]) {
  let calls = 0;
  const models = await listModels({
    provider: chat,
    credentials,
    async fetch(url, init) {
      calls += 1;
      assert.equal(String(url), "https://provider.test/v1/models");
      assert.equal(init.method, "GET");
      assert.equal(new Headers(init.headers).get("authorization"), "Bearer catalog-key");
      return Response.json({
        object: "list",
        data: [
          { id: "z-model" },
          { id: "a-model" },
          { id: "z-model" },
          { id: "" },
          { nope: true },
        ],
      });
    },
  });
  assert.deepEqual(models, ["a-model", "z-model"]);
  assert.equal(calls, 1, `${surface} listModels must perform one explicit request`);

  // Anthropic uses /v1/models with x-api-key and a version header; keyless
  // local providers send no credential at all.
  await listModels({
    provider: { protocol: "anthropic-messages", base_url: "https://api.anthropic.test", auth: { type: "x-api-key", env: "CATALOG_KEY" } },
    credentials,
    async fetch(url, init) {
      const headers = new Headers(init.headers);
      assert.equal(String(url), "https://api.anthropic.test/v1/models");
      assert.equal(headers.get("x-api-key"), "catalog-key");
      assert.equal(headers.get("anthropic-version"), "2023-06-01");
      assert.equal(headers.has("authorization"), false);
      return Response.json({ data: [] });
    },
  });
  await listModels({
    provider: { protocol: "openai-chat-completions", base_url: "http://localhost:11434/v1", auth: { type: "none" } },
    async fetch(_url, init) {
      assert.equal(new Headers(init.headers).has("authorization"), false);
      return Response.json({ data: [] });
    },
  });

  await assert.rejects(listModels({}), (error) => error instanceof TypeError && error.message.includes("provider"));
  await assert.rejects(
    listModels({ provider: chat, credentials: {}, fetch: () => assert.fail("must not fetch without a credential") }),
    (error) => error instanceof TypeError && error.message.includes("CATALOG_KEY"),
  );
  let httpErrorCancelled = 0;
  await assert.rejects(
    listModels({
      provider: chat,
      credentials,
      fetch: async () => new Response(new ReadableStream({
        pull() {},
        cancel() {
          httpErrorCancelled += 1;
          throw new Error("injected HTTP cleanup failure");
        },
      }), { status: 503 }),
    }),
    (error) => error instanceof Error && error.message.includes("503") && !error.message.includes("catalog-key"),
  );
  assert.equal(httpErrorCancelled, 1, `${surface} must cancel an HTTP error body without masking the status error`);
  await assert.rejects(
    listModels({ provider: chat, credentials, fetch: async () => Response.json({ object: "list" }) }),
    (error) => error instanceof TypeError && error.message.includes("model catalog"),
  );
  let declaredOversizeCancelled = 0;
  await assert.rejects(
    listModels({
      provider: chat,
      credentials,
      fetch: async () => new Response(new ReadableStream({
        pull() {},
        cancel() { declaredOversizeCancelled += 1; },
      }), { headers: { "content-length": String(4 * 1024 * 1024 + 1) } }),
    }),
    (error) => error instanceof RangeError && error.message.includes("4194304"),
  );
  assert.equal(declaredOversizeCancelled, 1, `${surface} must cancel a body rejected by declared size`);
  await assert.rejects(
    listModels({
      provider: chat,
      credentials,
      fetch: async () => new Response(new ReadableStream({
        start(controller) {
          controller.enqueue(new Uint8Array(4 * 1024 * 1024 + 1));
        },
        cancel() {
          throw new Error("injected cancellation failure");
        },
      })),
    }),
    (error) => error instanceof RangeError && error.message.includes("4194304"),
  );
}

console.log("explicit Node and browser model discovery passed");
