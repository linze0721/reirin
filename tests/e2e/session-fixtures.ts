import { readFileSync } from "node:fs";
import { join } from "node:path";

/** Resolve on every read: tree generations are immutable, but tree-head moves. */
export function sessionEventsPath(sessionDir: string): string {
  let head: string;
  try {
    head = readFileSync(join(sessionDir, "tree-head"), "utf8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return join(sessionDir, "events.jsonl");
    }
    throw error;
  }
  if (head.length > 32 || !/^[0-9]+\n$/.test(head) || BigInt(head.trim()) === 0n || BigInt(head.trim()) > 0xffffffffffffffffn) {
    throw new Error(`Invalid session tree head in ${sessionDir}`);
  }
  return join(sessionDir, `tree-${BigInt(head.trim())}.jsonl`);
}

/** Raw authoritative projection: the selected tree generation, or the linear events.jsonl without a head. */
export function readSessionEvents(sessionDir: string) {
  return readFileSync(sessionEventsPath(sessionDir));
}
