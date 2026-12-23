import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { REIRIN_BIN } from "../evals/eval-helpers";
import {
  FAKE_PROVIDER_MODEL,
  hasEmptyComposer,
  TmuxSession,
  tmuxAvailable,
  writeFakeProviderSettings,
} from "./tmux-helpers";

/** HOME with a configured provider but no stored key, so startup has no model access. */
function keylessHome(home: string, settings: Record<string, unknown> = {}): string {
  writeFakeProviderSettings(home, {
    providerDefinition: () => ({
      protocol: "openai-chat-completions",
      base_url: "http://127.0.0.1:9/v1",
      auth: { type: "bearer" },
      model_metadata: { [FAKE_PROVIDER_MODEL]: { context_window: 200_000 } },
    }),
  }, settings);
  rmSync(join(home, ".reirin", "credentials.json"), { force: true });
  return home;
}

const SKIP_TMUX = !tmuxAvailable();
const TIMEOUT = 30_000;

let session: TmuxSession | null = null;

afterEach(async () => {
  if (session) { await session.kill(); session = null; }
});

describe.skipIf(SKIP_TMUX)("tui: fresh-session commands", () => {
  test(
    "statusline shows context usage and the workspace with its Git branch by default",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-statusline-default-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace-default");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(join(workspace, ".git"), { recursive: true });
      writeFileSync(join(workspace, ".git", "HEAD"), "ref: refs/heads/default-branch\n");
      writeFileSync(stderrPath, "");

      try {
        session = await TmuxSession.create({
          cwd: workspace,
          env: {
            HOME: keylessHome(home),
          },
          stderrPath,
          width: 100,
          height: 30,
        });

        const pane = await session.waitForComposer(10_000);
        expect(pane).toMatch(/^.*0k\/200k 0%\s+.*\/workspace-default \(default-branch\)$/m);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "statusline refreshes the working directory and Git branch",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-statusline-")));
      const home = join(root, "home");
      const repository = join(root, "repository");
      const workspace = join(repository, "packages", "status-root");
      const headPath = join(repository, ".git", "HEAD");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".reirin"), { recursive: true });
      mkdirSync(join(repository, ".git"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(headPath, "ref: refs/heads/initial-branch\n");
      writeFileSync(
        join(home, ".reirin", "settings.json"),
        `${JSON.stringify({ statusLine: { workspace: true }, fast_mode: false })}\n`,
      );
      writeFileSync(stderrPath, "");

      try {
        session = await TmuxSession.create({
          cwd: workspace,
          env: {
            HOME: keylessHome(home),
          },
          stderrPath,
          width: 100,
          height: 30,
        });

        const initial = await session.waitForPane(
          (pane) => pane.includes("status-root") && pane.includes("initial-branch"),
          10_000,
        );
        expect(initial).not.toContain("⚡︎");

        writeFileSync(headPath, "ref: refs/heads/refreshed-branch\n");
        await session.resizeWindow(101, 30);
        await session.waitForPane(
          (pane) => pane.includes("status-root") && pane.includes("refreshed-branch"),
          5_000,
        );

        writeFileSync(headPath, "0123456789abcdef0123456789abcdef01234567\n");
        await session.resizeWindow(100, 30);
        await session.waitForText("detached:0123456789ab", 5_000);

        expect(session.isAlive()).toBe(true);

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(5_000)).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.each([false, true])(
    "/new restores the launch header (provider configured: %s)",
    async (configured) => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-fresh-session-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      writeFileSync(stderrPath, "");

      const version = execFileSync(REIRIN_BIN, ["--version"], { encoding: "utf8" }).trim();
      expect(version).toMatch(/^(?:[0-9a-f]{12}|unknown)$/);
      const banner = `reirin ${version}\nType a request below to get started.`;

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: configured ? keylessHome(home) : home,
          },
          stderrPath,
          width: 120,
          height: 40,
        });

        const initial = await session.waitForText(banner, 10_000);
        expect(initial.split(banner)).toHaveLength(2);

        for (let i = 0; i < 3; i++) {
          await session.sendText("/status");
          await session.waitForText(/^ +Model +\S/m, 5_000);
          await session.sendText("/new");
          const pane = await session.waitForPane(
            (value) =>
              value.includes(banner) &&
              !/^ +Model +\S/m.test(value) &&
              hasEmptyComposer(value),
            5_000,
          );
          expect(pane.split(banner)).toHaveLength(2);
          expect(session.isAlive()).toBe(true);
        }

        await session.sendText("/new");
        const repeated = await session.waitForPane(
          (value) => value.includes(banner) && hasEmptyComposer(value),
          5_000,
        );
        expect(repeated.split(banner)).toHaveLength(2);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "NO_COLOR keeps the caret and bold while emitting no color escape",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-no-color-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      writeFileSync(stderrPath, "");

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: keylessHome(home),
            NO_COLOR: "1",
            COLORTERM: "truecolor",
          },
          stderrPath,
          width: 120,
          height: 40,
        });
        await session.waitForComposer(10_000);
        await session.sendLiteralText("/");
        await session.waitForPane((pane) => pane.includes("❯ /"), 5_000);
        const escapes = await session.capturePaneEscapes();
        const colorSgr = [...escapes.matchAll(/\x1b\[([0-9;:]*)m/g)].filter(([, params]) =>
          params!.split(";").some((param) => /^(3[0-9]|4[0-9]|9[0-7]|10[0-7]|58|59)(:|$)/.test(param)),
        );
        expect(colorSgr).toEqual([]);
        expect(escapes).toContain("❯");
        expect(escapes).toMatch(/\x1b\[(?:[0-9;]*;)?1(?:;[0-9;]*)?m/);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(SKIP_TMUX)("tui: MCP startup", () => {
  test(
    "unresponsive MCP discovery does not block startup or shutdown",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-mcp-startup-")));
      const home = join(root, "home");
      mkdirSync(join(home, ".reirin"), { recursive: true });

      let discoveryRequests = 0;
      const server = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const body = await request.text();
          if (body.includes('"method":"initialize"')) discoveryRequests += 1;
          return await new Promise<Response>(() => {});
        },
      });
      writeFileSync(
        join(home, ".reirin", "mcp.json"),
        JSON.stringify({
          mcp: {
            pending: {
              type: "http",
              url: `http://127.0.0.1:${server.port}`,
              enabled: true,
            },
          },
        }),
      );

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: keylessHome(home),
          },
        });
        const pane = await session.waitForComposer(5_000);
        expect(hasEmptyComposer(pane)).toBe(true);
        const startupDeadline = Date.now() + 5_000;
        while (discoveryRequests < 1 && Date.now() < startupDeadline) {
          await Bun.sleep(25);
        }
        expect(discoveryRequests).toBe(1);

        await session.sendText("/mcp");
        const summary = await session.waitForText("MCP 1", 5_000);
        expect(summary).toContain("pending");
        expect(summary).toContain("Connecting");
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("[Servers]"), 5_000);
        const beforeListMenu = await session.captureFullScrollback();
        await session.sendText("/mcp list");
        const listMenu = await session.waitForText("[Servers]", 5_000);
        expect(listMenu).toContain("pending");
        expect(listMenu).toContain("Connecting");
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("[Servers]"), 5_000);
        expect(await session.captureFullScrollback()).toBe(beforeListMenu);

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(5_000)).toBe(true);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        server.stop(true);
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(SKIP_TMUX)("tui: custom themes", () => {
  async function startThemedSession(
    root: string,
    themeFiles: Record<string, unknown>,
    options: { settingsTheme: string; colorFgBg: string },
  ): Promise<{ pane: string; escapes: string; stderrPath: string }> {
    const home = join(root, "home");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".reirin", "themes"), { recursive: true });
    for (const [file, contents] of Object.entries(themeFiles)) {
      writeFileSync(join(home, ".reirin", "themes", file), JSON.stringify(contents));
    }
    writeFileSync(stderrPath, "");

    session = await TmuxSession.create({
      cwd: root,
      env: {
        HOME: keylessHome(home, { theme: options.settingsTheme }),
        COLORFGBG: options.colorFgBg,
        COLORTERM: undefined,
        TERM_PROGRAM: "Apple_Terminal",
        // Theme colors are asserted.
        NO_COLOR: undefined,
      },
      stderrPath,
      width: 100,
      height: 30,
    });
    const pane = await session.waitForComposer(10_000);
    const escapes = await session.capturePaneEscapes();
    return { pane, escapes, stderrPath };
  }

  test(
    "settings.json selects a VS Code theme file from ~/.reirin/themes",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-theme-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".reirin", "themes"), { recursive: true });
      writeFileSync(
        join(home, ".reirin", "themes", "e2e-accent.json"),
        JSON.stringify({
          name: "E2E Accent",
          colors: { "editor.foreground": "#FF0000" },
        }),
      );
      writeFileSync(stderrPath, "");

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: keylessHome(home, { theme: "e2e-accent" }),
            COLORFGBG: "15;0",
            COLORTERM: undefined,
            TERM_PROGRAM: "Apple_Terminal",
            NO_COLOR: undefined,
          },
          stderrPath,
          width: 100,
          height: 30,
        });

        const pane = await session.waitForComposer(10_000);
        expect(pane).toContain("Type a request below to get started.");
        const escapes = await session.capturePaneEscapes();
        // editor.foreground #FF0000 quantizes to xterm-256 color 196 without
        // truecolor (Apple_Terminal), and themes the hint text at startup.
        expect(escapes).toContain("38;5;196");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  const darkPair = { "e2e-pair-dark.json": { name: "Pair Dark", type: "dark", colors: { divider: "#0000FF" } } };
  const redTheme = { "e2e-accent.json": { name: "E2E Accent", type: "dark", colors: { divider: "#FF0000" } } };
  // Colors are xterm-256 indexes of the quantized theme slots (Apple_Terminal has no truecolor).
  for (const { name, files, options, present, absent } of [
    {
      name: "pinned theme swaps to its sibling variant on a mismatched terminal",
      files: { ...darkPair, "e2e-pair-light.json": { name: "Pair Light", type: "light", colors: { divider: "#00FF00" } } },
      options: { settingsTheme: "e2e-pair-dark", colorFgBg: "0;15" },
      present: ["38;5;46"],
      absent: ["38;5;21"],
    },
    {
      name: "pinned theme falls back to the builtin variant when no sibling exists",
      files: darkPair,
      options: { settingsTheme: "e2e-pair-dark", colorFgBg: "0;15" },
      present: ["38;5;233"],
      absent: ["38;5;21"],
    },
    {
      name: "a sibling whose declared variant also mismatches falls back to builtin",
      files: { ...darkPair, "e2e-pair-light.json": { name: "Pair Light", type: "dark", colors: { divider: "#00FF00" } } },
      options: { settingsTheme: "e2e-pair-dark", colorFgBg: "0;15" },
      present: ["38;5;233"],
      absent: ["38;5;46", "38;5;21"],
    },
    {
      name: "settings.json selects a custom theme on a matching terminal",
      files: redTheme,
      options: { settingsTheme: "e2e-accent", colorFgBg: "15;0" },
      present: ["38;5;196"],
      absent: [],
    },
  ] as const) {
    test(
      name,
      async () => {
        const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-theme-table-")));
        try {
          const { pane, escapes, stderrPath } = await startThemedSession(root, files, options);
          expect(pane).toContain("Type a request below to get started.");
          for (const code of present) expect(escapes).toContain(code);
          for (const code of absent) expect(escapes).not.toContain(code);
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) {
            await session.kill();
            session = null;
          }
          rmSync(root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  test(
    "settings-pinned variant ignores live terminal mode flips",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "reirin-e2e-theme-pin-")));
      try {
        const { pane, escapes, stderrPath } = await startThemedSession(
          root,
          {},
          { settingsTheme: "dark", colorFgBg: "15;0" }, // dark terminal, pinned dark
        );
        expect(pane).toContain("Type a request below to get started.");
        expect(escapes).toContain("38;5;231"); // reirin-dark primary
        expect(escapes).not.toContain("38;5;233"); // reirin-light primary

        // The terminal reports a light-mode change mid-session (DEC 997);
        // a pinned variant must not follow it.
        session!.sendKeysImmediate(["-H", "1b", "5b", "3f", "39", "39", "37", "3b", "32", "6e"]);
        await new Promise((resolve) => setTimeout(resolve, 1500));

        const after = await session!.capturePaneEscapes();
        expect(after).toContain("38;5;231");
        expect(after).not.toContain("38;5;233");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});
