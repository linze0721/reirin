import { contentText, parseGatewayRequest } from "./conditional-guidance-oracle";
import { expect } from "bun:test";

const permissionModeContext = {
  ask: '<runtime_context topic="permissions">permission mode is ask; sensitive calls may require approval.</runtime_context>',
  auto: '<runtime_context topic="permissions">permission mode is auto; unresolved actions get safety review.</runtime_context>',
  "full-access": "",
} as const;

export function expectPermissionModeContext(
  body: string,
  mode: keyof typeof permissionModeContext,
) {
  const messages = parseGatewayRequest(body).prompt!.map((message) => ({
    role: message.role,
    text: contentText(message.content),
  }));
  const expected = permissionModeContext[mode];
  if (expected === "") {
    expect(
      messages.some((message) => message.text.includes('<runtime_context topic="permissions">')),
    ).toBe(false);
    for (const context of Object.values(permissionModeContext)) {
      if (!context) continue;
      expect(messages.some((message) => message.text === context)).toBe(false);
    }
    return;
  }

  const matching = messages.filter((message) => message.text === expected);
  expect(matching).toHaveLength(1);
  for (const [candidateMode, context] of Object.entries(permissionModeContext)) {
    if (candidateMode === mode || !context) continue;
    expect(messages.some((message) => message.text === context)).toBe(false);
  }
  expect(matching[0]!.role).toBe("system");
}
