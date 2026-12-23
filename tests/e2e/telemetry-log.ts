import { readFileSync } from "node:fs";

export type TelemetryLog = {
  type: "log";
  t: number;
  level: string;
  scope: string;
  event: string | null;
  body: string;
  trace_id: string;
  span_id: string;
  attrs: Record<string, unknown>;
};

export type TelemetrySpan = {
  type: "span";
  t: number;
  ms: number;
  name: string;
  trace_id: string;
  span_id: string;
  parent_span_id: string | null;
  status: string;
  attrs: Record<string, unknown>;
  events: unknown[];
};

export type LogQuery = {
  scope?: string;
  event?: string;
  bodyIncludes?: string | readonly string[];
};

export type TelemetryRecords = { spans: TelemetrySpan[]; logs: TelemetryLog[] };

/** Read complete JSONL records; an in-progress trailing write is retried by callers. */
export function parseTelemetry(text: string): TelemetryRecords {
  const spans: TelemetrySpan[] = [];
  const logs: TelemetryLog[] = [];
  const lines = text.split("\n");
  for (let index = 0; index < lines.length; index++) {
    const line = lines[index]!.trim();
    if (!line) continue;
    let record: TelemetryLog | TelemetrySpan;
    try {
      record = JSON.parse(line);
    } catch (error) {
      if (index === lines.length - 1 && !text.endsWith("\n")) break;
      throw error;
    }
    if (record.type === "span") spans.push(record);
    else if (record.type === "log") logs.push(record);
    else throw new Error(`Unexpected telemetry record at line ${index + 1}`);
  }
  return { spans, logs };
}

export function readTelemetry(path: string): TelemetryRecords {
  let text: string;
  try {
    text = readFileSync(path, "utf8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return { spans: [], logs: [] };
    throw error;
  }
  return parseTelemetry(text);
}

export function matchesLog(log: TelemetryLog, query: LogQuery): boolean {
  if (query.scope !== undefined && log.scope !== query.scope) return false;
  if (query.event !== undefined && log.event !== query.event) return false;
  const needles = typeof query.bodyIncludes === "string"
    ? [query.bodyIncludes]
    : query.bodyIncludes ?? [];
  return needles.every((needle) => log.body.includes(needle));
}

export function findLog(logs: readonly TelemetryLog[], query: LogQuery): TelemetryLog | undefined {
  return logs.find((log) => matchesLog(log, query));
}
