import { readFile } from "node:fs/promises";
import { parseArgs } from "node:util";
import type { RunRecord } from "./metrics";

const number = new Intl.NumberFormat("en-US", { maximumFractionDigits: 2 });
const share = new Intl.NumberFormat("en-US", { style: "percent", maximumFractionDigits: 1 });

function cell(values: (number | null | undefined)[], formatter = number): string {
  const available = values.filter((value): value is number => value != null);
  if (available.length < 3) return values.map(value => value == null ? "n/a" : formatter.format(value)).join(", ");
  available.sort((a, b) => a - b);
  const middle = Math.floor(available.length / 2);
  const median = available.length % 2 === 0 ? (available[middle - 1]! + available[middle]!) / 2 : available[middle]!;
  const missing = values.length - available.length;
  return `${formatter.format(median)} [${formatter.format(available[0]!)}–${formatter.format(available.at(-1)!)}]${missing ? ` (${missing} n/a)` : ""}`;
}

async function main(args: string[]) {
  const { positionals: [path, ...extra], values } = parseArgs({
    args, allowPositionals: true, options: {
      source: { type: "string", default: "deepswe" }, "open-egress": { type: "boolean" }, help: { type: "boolean" },
    },
  });
  if (values.help) { console.log("Usage: bun run tests/evals/speed/report.ts [--source deepswe|semantic-audit] [--open-egress] <out>/runs.jsonl"); return; }
  if (!path || extra.length) throw new Error("Provide the path to runs.jsonl; see --help");
  const { source } = values;
  if (source !== "deepswe" && source !== "semantic-audit") throw new Error("--source requires deepswe or semantic-audit");
  const audit = source === "semantic-audit";
  const egress = audit || values["open-egress"] ? "open" : "restricted";
  const tasks = new Map<string, Map<string, RunRecord[]>>();
  for (const line of (await readFile(path, "utf8")).split("\n")) {
    if (!line.trim()) continue;
    const run = JSON.parse(line) as RunRecord;
    if (run.kind !== "task" || (run.source ?? "deepswe") !== source || (run.egress ?? "open") !== egress) continue;
    const configs = tasks.get(run.task) ?? new Map<string, RunRecord[]>();
    if (!tasks.has(run.task)) tasks.set(run.task, configs);
    const key = JSON.stringify([run.config, run.code_llm_model]);
    const runs = configs.get(key) ?? [];
    if (!configs.has(key)) configs.set(key, runs);
    runs.push(run);
  }
  if (!tasks.size) { console.log(`No ${egress}-egress ${source} task runs (plumbing runs are excluded).`); return; }
  for (const [task, configs] of tasks) {
    console.log(`## ${task} (${egress} egress)\n`);
    const columns = ["Config", "Runs", "Passes",
      ...(audit ? ["Reward", "Recall", "False positives"] : []),
      "Wall ms", "Steps", "OK model ms", "Failed model ms", "Tool ms", "Input tokens", "Cached share", "Output tokens",
      ...(audit ? ["RLM calls", "Spec. launched", "Spec. hits", "Spec. wasted", "Spec. stale", "Spec. saved ms"] : []),
    ];
    console.log(`| ${columns.join(" | ")} |`);
    console.log(`| --- |${" ---: |".repeat(columns.length - 1)}`);
    for (const runs of configs.values()) {
      const { config, code_llm_model } = runs[0]!;
      const label = code_llm_model ? `${config} (${code_llm_model.replaceAll("|", "\\|")})` : config;
      const passes = runs.filter(run => run.reward_emitted && run.reward === 1).length;
      const input = runs.map(run => run.metrics?.tokens.input);
      const cached = runs.map(({ metrics }) => metrics && metrics.tokens.input > 0
        ? metrics.tokens.cache_read_input / metrics.tokens.input
        : null);
      console.log(`| ${[
        label, runs.length, passes,
        ...(audit ? [
          cell(runs.map(run => run.reward_emitted ? run.reward : null)),
          cell(runs.map(run => run.recall), share),
          cell(runs.map(run => run.false_positives?.length)),
        ] : []),
        cell(runs.map(run => run.wall_ms)),
        cell(runs.map(run => run.metrics?.steps.count)),
        cell(runs.map(run => run.metrics?.chat.ok.ms)),
        cell(runs.map(run => run.metrics?.chat.failed.ms)),
        cell(runs.map(run => run.metrics?.tools.ms)),
        cell(input), cell(cached, share), cell(runs.map(run => run.metrics?.tokens.output)),
        ...(audit ? [
          cell(runs.map(run => run.metrics?.rlm_calls)),
          ...(["launched", "hit", "wasted", "stale", "saved_ms"] as const).map(key =>
            cell(runs.map(run => run.metrics?.speculation?.[key]))),
        ] : []),
      ].join(" | ")} |`);
    }
    console.log();
  }
}

if (import.meta.main) await main(process.argv.slice(2)).catch(error => {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
});
