import { expect } from "bun:test";
import { chatContentText, parseChatRequest } from "../tmux-helpers";

/** Verbatim request bytes around the top-level `messages` array, and each element exactly as sent. */
function rawMessages(body: string): { head: string; messages: string[]; tail: string } {
  // Encoded strings escape quotes, so this literal can only be the top-level key.
  const marker = ",\"messages\":[";
  const start = body.indexOf(marker);
  expect(start).toBeGreaterThan(0);
  const open = start + marker.length;
  const messages: string[] = [];
  let depth = 0;
  let element = open;
  let inString = false;
  let escaped = false;
  for (let index = open; index < body.length; index++) {
    const char = body[index];
    if (inString) {
      if (escaped) escaped = false;
      else if (char === "\\") escaped = true;
      else if (char === "\"") inString = false;
    } else if (char === "\"") inString = true;
    else if (char === "{" || char === "[") depth++;
    else if (char === "," && depth === 0) {
      messages.push(body.slice(element, index));
      element = index + 1;
    } else if (char === "}" || char === "]") {
      if (depth-- > 0) continue;
      if (index > element) messages.push(body.slice(element, index));
      // A scanner fault must not hide behind a plausible split.
      expect(messages.map(message => JSON.parse(message))).toEqual(parseChatRequest(body).messages);
      return { head: body.slice(0, open), messages, tail: body.slice(index) };
    }
  }
  throw new Error("unterminated messages array");
}

/** Preserve every root request byte, adding only its completed reply and one user instruction. */
export function assertFrozenPrefix(root: string, frozen: string, reply: string | null): string {
  const before = rawMessages(root);
  const after = rawMessages(frozen);
  const completed = reply === null ? [] : [JSON.stringify({ role: "assistant", content: reply })];
  const instruction = after.messages.at(-1)!;
  const text = chatContentText(parseChatRequest(frozen).messages.at(-1)!.content);
  expect(instruction).toBe(JSON.stringify({ role: "user", content: text }));
  expect(after.head).toBe(before.head);
  expect(after.tail).toBe(before.tail);
  expect(after.messages.slice(0, -1)).toEqual([...before.messages, ...completed]);
  expect(frozen).toBe(`${before.head}${[...before.messages, ...completed, instruction].join(",")}${before.tail}`);
  return text;
}
