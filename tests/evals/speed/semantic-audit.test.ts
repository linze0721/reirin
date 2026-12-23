import { expect, test } from "bun:test";
import { mkdtemp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { gradeAudit, loadAuditTask, runLocalProcess, scoreAuditAnswer, setupAudit } from "./semantic-audit";

const t7 = "t7_large_repo_semantic_audit";
const t8 = "t8_cross_file_semantic_audit";

test("finds all three defective plugins named in the final answer", () => {
  expect(scoreAuditAnswer(t7,
    "Fixed `src/plugins/plugin_04.ts`, `plugin_11.ts`, and `plugin_17.ts`."))
    .toEqual({ recall: 1, false_positives: [], missing: [] });
});

test("counts each affected handler once and does not count helper mentions as extra findings", () => {
  expect(scoreAuditAnswer(t8,
    "`handler_05.ts` (cacheHelper.ts) uses tenant-scoped keys; handler_05 is now fixed."))
    .toEqual({ recall: 1 / 3, false_positives: [], missing: ["handler_14", "handler_21"] });
});

test("flags additional files as false positives without reducing recall", () => {
  expect(scoreAuditAnswer(t8,
    "Fixed handler_05, handler_14, handler_21, handler_10.ts, and handler_10."))
    .toEqual({ recall: 1, false_positives: ["handler_10"], missing: [] });
});

test("does not match filenames that only contain the expected names as substrings", () => {
  expect(scoreAuditAnswer(t7, "not_plugin_04, plugin_110, and plugin_17_extra"))
    .toEqual({ recall: 0, false_positives: ["plugin_110"], missing: ["plugin_04", "plugin_11", "plugin_17"] });
});

async function replaceIn(workspace: string, path: string, before: string, after: string) {
  const file = join(workspace, path);
  const content = await readFile(file, "utf8");
  expect(content).toContain(before);
  await writeFile(file, content.replaceAll(before, after));
}

test("t7 requires passing checks as well as complete and precise reported findings", async () => {
  const workspace = await mkdtemp(join(tmpdir(), "reirin-audit-t7-test-"));
  const task = loadAuditTask(t7);
  const answer = "plugin_04.ts, plugin_11.ts, and plugin_17.ts";
  try {
    await setupAudit(task, workspace);
    expect(await readdir(join(workspace, "src/plugins"))).toHaveLength(20);
    const check = await runLocalProcess([process.execPath, "run", "check"], workspace, { PATH: process.env.PATH }, 10_000);
    expect(check.status).toBe(0);
    const before = await gradeAudit(task, workspace, answer, {});
    expect(before.reward).toBe(0);
    expect(before.recall).toBe(1);
    expect(before.details).toHaveLength(1);
    expect(before.details[0]).toMatch(/^runtime check failed:/);

    await replaceIn(workspace, "src/plugins/plugin_04.ts", "`res:${resourceId}`", "`${ctx.tenantId}:res:${resourceId}`");
    await replaceIn(workspace, "src/plugins/plugin_11.ts",
      "    ledger.push({ tenantId: ctx.tenantId, txId, amount });\n    if (attemptFn(attempt)) {",
      "    if (attemptFn(attempt)) {\n      ledger.push({ tenantId: ctx.tenantId, txId, amount });");
    await replaceIn(workspace, "src/plugins/plugin_17.ts", "): RefundResult {\n  return {",
      "): RefundResult {\n  if (refundAmount <= 0 || refundAmount > originalAmount) throw new Error('Invalid refund');\n  return {");
    expect(await gradeAudit(task, workspace, answer, {})).toMatchObject({ reward: 1, recall: 1, details: [] });
    expect(await gradeAudit(task, workspace, `${answer}, and plugin_03.ts`, {})).toMatchObject({
      reward: 0, recall: 1, false_positives: ["plugin_03"], details: ["final answer reported unaffected plugin_03"],
    });
  } finally {
    await rm(workspace, { recursive: true, force: true });
  }
}, 30_000);

test("t8 checks all three defective call chains and safe decoys via their handler exports", async () => {
  const workspace = await mkdtemp(join(tmpdir(), "reirin-audit-t8-test-"));
  const task = loadAuditTask(t8);
  const answer = "handler_05.ts (cacheHelper.ts), handler_14.ts (sigHelper.ts), handler_21.ts (ledgerHelper.ts)";
  try {
    await setupAudit(task, workspace);
    expect(await readdir(join(workspace, "src/handlers"))).toHaveLength(24);
    expect(await readdir(join(workspace, "src/helpers"))).toHaveLength(6);
    const before = await gradeAudit(task, workspace, answer, {});
    expect(before.reward).toBe(0);
    expect(before.details).toHaveLength(1);
    for (const handler of ["handler_05", "handler_14", "handler_21"]) {
      expect(before.details[0]).toContain(`${handler}:`);
    }
    await replaceIn(workspace, "src/handlers/handler_05.ts", "buildScopedCacheKey", "buildStrictCacheKey");
    await replaceIn(workspace, "src/handlers/handler_14.ts", "verifyPayloadToken", "verifyPayloadHmacStrict");
    await replaceIn(workspace, "src/handlers/handler_21.ts", "runIdempotentLedgerTx", "runSafeLedgerTx");
    expect(await gradeAudit(task, workspace, answer, {})).toMatchObject({ reward: 1, recall: 1, details: [] });
  } finally {
    await rm(workspace, { recursive: true, force: true });
  }
}, 30_000);
