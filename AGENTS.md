# AGENTS.md

[STANDARD.md](STANDARD.md) is the single source of truth for rules, contracts, and layout, and [HAND.md](HAND.md) covers user-facing behavior; read the matching `STANDARD.md` section before changing any area.

## Declaring Work Ready

Exercise the freshly built `./zig-out/bin/reirin` binary on the happy path before declaring work ready, done, or complete. Passing unit tests alone is necessary but not sufficient because tests may skip the full runtime, TTY attachment, or background threads.

1. `zig build` succeeds.
2. Focused tests for the changed path pass locally.
3. `./zig-out/bin/reirin` (or its absolute path from this checkout) completes at least one real end-to-end interaction exercising the change; verify with this binary only, never `PATH` `reirin` or `~/.reirin/bin/reirin`, and never copy binaries into `~/.reirin/bin/`.
4. The process exits without aborting, stderr is clean, and behavior matches your report.

When the user reports a fix still fails, assume your fix is incomplete and investigate further. If you cannot run `./zig-out/bin/reirin` in your environment, state that explicitly and ask the user to verify.

## Where Rules Live

- **Zig code** (allocators, errors, JSON, `std.Io` and 0.16 APIs): [STANDARD.md#zig-约定--zig-patterns](STANDARD.md#zig-约定--zig-patterns)
- **Toolchain & style** (Zig 0.16, Bun, formatting, naming, public surface): [STANDARD.md#语言与工具链--language-and-toolchain](STANDARD.md#语言与工具链--language-and-toolchain)
- **Features, commands & module boundaries** (ownership, specs, CLI/slash wiring, i18n): [STANDARD.md#架构边界--architecture-boundaries](STANDARD.md#架构边界--architecture-boundaries)
- **Config, settings & session state** (precedence, `.reirin.json`, `~/.reirin/`): [STANDARD.md#配置与状态--configuration-and-state](STANDARD.md#配置与状态--configuration-and-state)
- **Tools & permissions** (`permission_mode`, rule order, auto-review evidence/verdicts): [STANDARD.md#权限--permissions](STANDARD.md#权限--permissions)
- **Tests** (Zig fast/full tiers, `test_discovery`, Bun E2E, MCP conformance): [STANDARD.md#测试--testing](STANDARD.md#测试--testing)
- **E2E files** (adding or removing root `tests/e2e/*.test.ts` PGSO entries): [STANDARD.md#pgso-语料--pgso-corpus](STANDARD.md#pgso-语料--pgso-corpus)
- **Render & resize bugs** (ANSI subset, `AlternateScreenOwner`, tmux, tape, Render Lab): [STANDARD.md#终端渲染--terminal-rendering](STANDARD.md#终端渲染--terminal-rendering)
- **Animations** (levels, static equivalents, `spec.zig`, desktop motion): [STANDARD.md#动画--animation](STANDARD.md#动画--animation)
- **Desktop & daemon protocol** (JSON-RPC framing, snapshots, interactions, Rust crates): [STANDARD.md#桌面客户端与守护进程协议--desktop-client-and-daemon-protocol](STANDARD.md#桌面客户端与守护进程协议--desktop-client-and-daemon-protocol)
- **Computer use** (local Unix-socket `reirin-computer`, permissions, input integrity, Xvfb): [STANDARD.md#computer-use](STANDARD.md#computer-use)
- **Subagents & side agents** (root observation bus, child lifecycle/resources): [STANDARD.md#子代理与旁路代理--subagents-and-side-agents](STANDARD.md#子代理与旁路代理--subagents-and-side-agents)
- **Crew** (read-only fortress projections, XP rules, cemetery, frame budgets): [STANDARD.md#crew](STANDARD.md#crew)
- **Long-turn memory** (arenas, superseded reads, durable request pins): [STANDARD.md#长回合记忆--long-turn-memory](STANDARD.md#长回合记忆--long-turn-memory)
- **Telemetry** (local JSONL logs, content boundary, ephemeral mode): [STANDARD.md#遥测--telemetry](STANDARD.md#遥测--telemetry)
- **Local verification & hooks** (scope, `.githooks/`, CI-equivalent gates, desktop): [STANDARD.md#本地验证--local-verification](STANDARD.md#本地验证--local-verification)
- **PRs, commits & labels** (`type:` labels, 72-char imperative titles, linear history): [STANDARD.md#拉取请求--pull-requests](STANDARD.md#拉取请求--pull-requests)
- **CI & releases** (Gitea runner, local mirrors, nightly packaging, Linux glibc ABI): [STANDARD.md#ci-与发布--ci-and-releases](STANDARD.md#ci-与发布--ci-and-releases)
- **Benchmarks & binary size** (2ms Linux startup budget, libreirin vs Pi, size diffs): [STANDARD.md#基准与体积--benchmarks-and-binary-size](STANDARD.md#基准与体积--benchmarks-and-binary-size)
- **Evals** (live-model harness, Navigator blind grading, Speed, Style): [STANDARD.md#评测--evals](STANDARD.md#评测--evals)
- **Docs to update** (`HAND.md`, `STANDARD.md`, `command_specs.zig`, `CHANGELOG.md`): [STANDARD.md#文档--documentation](STANDARD.md#文档--documentation)
- **Glossary & code map** (canonical terms and repository directory layout): [STANDARD.md#术语--glossary](STANDARD.md#术语--glossary), [STANDARD.md#代码地图--code-map](STANDARD.md#代码地图--code-map)

## Guardrails

- Integrate all sensitive tool behavior with `src/core/permissions/permissions.zig`.
- Keep `src/main.zig` as the composition root only; place feature logic in its owning module under `src/core/`, `src/tools/`, `src/ui/`, or `src/providers/`.
- Expose configuration through settings or CLI flags rather than `REIRIN_*` environment variables.
- Use Zig standard-library dependencies only unless external dependencies are discussed.
- Keep `zig fmt --check src/` and `scripts/check-public-surface.sh` passing; write prose without emojis or `--` dashes.
- Keep one authoritative execution path by migrating callers directly, and keep `.reirin/`, `.zig-cache/`, and `zig-out/` untracked.
- Update `src/test_discovery.json` and `src/test_discovery.zig` when adding, moving, or removing Zig tests, and `scripts/pgso/corpus.json` when adding or removing root `tests/e2e/*.test.ts` files.
