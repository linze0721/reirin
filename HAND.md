# HAND

`reirin` 是模型无关的原生编码代理（CLI、守护进程、桌面端、MCP 服务器、远程桌面代理与嵌入 SDK）。本手册面向用户与运维人员；仓库索引见 [README.md](README.md)，贡献者规范、术语表、子系统契约与代码地图见 [STANDARD.md](STANDARD.md)。\
`reirin` is a model-agnostic native coding agent (CLI, daemon, desktop app, MCP server, remote desktop agent, and embedding SDK). This handbook is for users and operators; see [README.md](README.md) for the repository index and [STANDARD.md](STANDARD.md) for contributor standards, glossary, subsystem contracts, and code map.

## 安装与更新 / Install and Update

- **发布渠道 / Channel**：仅有 nightly 预发布渠道；从[发布仓库](https://git.jsnu.cc/somnus/reirin-releases/releases/tag/nightly)下载平台归档与 `SHA256SUMS`，保留随附的 `LICENSE` 与 `THIRD_PARTY_NOTICES.md`。控制端归档含 `reirin`、`reirin-computer`、`reirin-mcp`；`reirin-computer-nightly-<target>` 为仅代理归档。\
  Nightly is the only channel; download the platform archive and `SHA256SUMS` from the [release repository](https://git.jsnu.cc/somnus/reirin-releases/releases/tag/nightly) and keep the bundled `LICENSE` and `THIRD_PARTY_NOTICES.md`. Controller archives contain `reirin`, `reirin-computer`, and `reirin-mcp`; `reirin-computer-nightly-<target>` is the agent-only archive.

| 目标 Target | 归档 Archive |
|---|---|
| `x86_64-linux-gnu` | `reirin-nightly-x86_64-linux-gnu.tar.gz` |
| `aarch64-linux-gnu` | `reirin-nightly-aarch64-linux-gnu.tar.gz` |
| `aarch64-macos` | `reirin-nightly-aarch64-macos.tar.gz` |
| `x86_64-windows-gnu` | `reirin-nightly-x86_64-windows-gnu.zip` |

### Linux 与 macOS / Linux and macOS

- **平台 / Platforms**：Linux 为动态链接 GNU/glibc 构建（非 musl），未建立最低 glibc 版本，请在每个目标发行版上测试确切归档。macOS 需保持 `reirin-computer.app` 完整（计算机代理的 macOS 权限身份），二进制为链接器 ad-hoc 签名。\
  Linux builds are dynamically linked GNU/glibc (not musl) with no established minimum glibc version; test the exact archive on each target distribution. On macOS keep `reirin-computer.app` intact (the computer agent's permission identity); binaries carry the linker's ad-hoc signature.
- **安装脚本 / Installer**：需要 Python 3；在授权检出中运行 `sh scripts/install.sh`，把 `reirin` 与 `reirin-computer`（macOS 另含 `reirin-computer.app`，不含 `reirin-mcp`）装入 `~/.reirin/bin`，拼接分卷并校验 SHA256；不修改 shell 配置，需自行把该目录加入 `PATH`。默认匿名 HTTPS 访问 `https://git.jsnu.cc` 的 `somnus/reirin-releases`，不跟随重定向；`--repo owner/repo`、`--base-url HTTPS_URL` 覆盖默认，私有仓库用 `--token TOKEN` 或 `REIRIN_GITEA_TOKEN`。\
  Requires Python 3; from an authorized checkout run `sh scripts/install.sh`. It installs `reirin` and `reirin-computer` (plus `reirin-computer.app` on macOS, never `reirin-mcp`) into `~/.reirin/bin`, joins parts, and verifies SHA256; it never edits shell profiles, so add that directory to `PATH`. Defaults to anonymous HTTPS from `somnus/reirin-releases` on `https://git.jsnu.cc` without redirects; `--repo owner/repo` and `--base-url HTTPS_URL` override, and a private repository takes `--token TOKEN` or `REIRIN_GITEA_TOKEN`.

### 分卷与校验 / Split Archives and Checksums

- **分卷 / Parts**：不超过 3 MiB 的归档为单一资产；更大的归档只以 `<archive>.part-001`、`.part-002` 等连续分卷发布，每卷不超过 3 MiB。`SHA256SUMS` 只记录完整归档名与整体摘要，解压前先拼接再校验。校验和只检测损坏，不是独立的发布者签名。\
  Archives of 3 MiB or less are single assets; larger ones ship only as consecutive `<archive>.part-001`, `.part-002`, ... parts of at most 3 MiB. `SHA256SUMS` lists only the full archive name and whole-file digest; join, then verify before extracting. A checksum detects corruption; it is not an independent publisher signature.

```sh
# 手动 Unix/macOS 下载；单一资产时跳过 cat / Manual Unix/macOS download; skip cat for a single asset
archive=reirin-nightly-x86_64-linux-gnu.tar.gz
cat "$archive".part-* > "$archive"
grep -F "  $archive" SHA256SUMS | shasum -a 256 -c -
```

### Windows

- **安装 / Install**：在 Windows Terminal 中使用 Windows PowerShell 5.1 或 PowerShell 7，以非管理员身份运行，无需 Gitea 令牌。安装器始终安装 nightly，拼接分卷并校验后把 `reirin.exe` 与 `reirin-computer.exe` 装入 `%LOCALAPPDATA%\reirin\bin` 并追加到用户 `PATH`；安装后重启其他终端。授权检出中也可运行 `& .\scripts\install.ps1`。\
  Use Windows PowerShell 5.1 or PowerShell 7 in Windows Terminal, without administrator rights; no Gitea token is needed. The installer always installs nightly, joins and verifies parts, installs `reirin.exe` and `reirin-computer.exe` into `%LOCALAPPDATA%\reirin\bin`, and appends it to the user `PATH`; restart other terminals afterwards. From an authorized checkout, `& .\scripts\install.ps1` also works.

```powershell
$installer = Join-Path $env:TEMP 'reirin-install.ps1'
Invoke-WebRequest -UseBasicParsing -Uri 'https://git.jsnu.cc/somnus/reirin-releases/raw/branch/main/install.ps1' -MaximumRedirection 0 -OutFile $installer -ErrorAction Stop
# 运行前先审阅脚本 / Review the downloaded script before running it.
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $installer
```

```powershell
# 手动下载：拼接分卷并在解压前校验 / Manual download: join parts and verify before extraction
$archive = 'reirin-nightly-x86_64-windows-gnu.zip'
$parts = @(Get-ChildItem -File "$archive.part-*" | Sort-Object Name)
if ($parts.Count -gt 0) {
    $destinationStream = [IO.File]::Create($archive)
    try {
        foreach ($part in $parts) {
            $sourceStream = [IO.File]::OpenRead($part.FullName)
            try { $sourceStream.CopyTo($destinationStream) } finally { $sourceStream.Dispose() }
        }
    } finally { $destinationStream.Dispose() }
}
$entry = @(Select-String -Path SHA256SUMS -Pattern "^[0-9a-fA-F]{64}  $([regex]::Escape($archive))$")
if ($entry.Count -ne 1) { throw "SHA256SUMS must contain exactly one entry for $archive" }
if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ine $entry[0].Line.Substring(0, 64)) {
    throw 'SHA256 mismatch; do not extract'
}
Expand-Archive -LiteralPath $archive -DestinationPath '.\reirin'
```

- **Shell 工具 / Shell tools**：优先使用 `PATH` 上的 `pwsh.exe`，否则 `powershell.exe`，以 `-NoLogo -NoProfile -NonInteractive -Command` 运行且不加载配置文件，请使用 PowerShell 语法。无 ConPTY，故没有持久 TTY 会话；取消只终止直接子进程，不保证整个进程树。Windows 支持为实验性，尚未经过 Windows 实机验证。\
  Uses `pwsh.exe` from `PATH`, else `powershell.exe`, with `-NoLogo -NoProfile -NonInteractive -Command` and no profiles, so use PowerShell syntax. There is no ConPTY, so no persistent TTY sessions; cancellation kills only the direct child, not the whole tree. Windows support is experimental and unverified on a Windows host.

### 源码构建 / Authorized Source Builds

```bash
zig build -Doptimize=ReleaseSafe   # 需要 Zig 0.16.0+ / requires Zig 0.16.0+
./zig-out/bin/reirin --version     # 12 位提交哈希，无 Git 时为 unknown / 12-char commit hash, or unknown without Git
```

### 自更新 / Self-Update

- **自动检查 / Automatic check**：原生交互启动成功后在后台检查，比较运行中的哈希与发布正文首行 `version: <12hex>`，任何不同即为可更新；提示提供 **Update now**、**Later**、**Skip this version**（跳过的哈希写入 profile）。`unknown` 版本、help、`ask`、ACP、MCP、嵌入/WASM 与基准运行从不自动检查。profile 专属 `update_check: false` 关闭自动检查，`/update` 与 CLI 始终可用。\
  After a successful native interactive startup, reirin checks in the background, comparing its hash with the release body's first `version: <12hex>` line; any difference is an update. The prompt offers **Update now**, **Later**, and **Skip this version** (the skipped hash is saved in the profile). `unknown` builds, help, `ask`, ACP, MCP, embedded/WASM, and benchmarks never auto-check. Profile-only `update_check: false` disables auto-checks; `/update` and the CLI stay available.

```bash
reirin update --check          # 只报告 / report only
reirin update --check --json   # 结构化结果 / structured result
reirin update                  # 终端中确认后安装 / ask, then install
reirin update --yes            # 不确认直接安装 / install without prompting
reirin update --yes --json     # 安装并输出 JSON / install and print JSON
```

- **安装语义 / Install semantics**：脚本与重定向输入必须用 `--yes`，`--json` 不代表同意。替换实际运行路径上的可执行文件，重启后生效；下载或校验失败时保持原安装；不提权。仅接受同源资产、拒绝重定向。测试可在 `~/.reirin/test.json` 设置 `update_base_url`，HTTP 仅限回环主机。\
  Scripts and redirected input need `--yes`; `--json` is not consent. It replaces the executable at its running path; restart to use it; a failed download or checksum leaves the install unchanged; it never elevates. Only same-origin assets are accepted and redirects are rejected. Tests may set `update_base_url` in `~/.reirin/test.json`; HTTP is allowed only for loopback hosts.

## 快速开始 / Get Started

```bash
cd your_project
reirin                                                  # 交互 shell / interactive shell
reirin ask "explain the changes in this repository"     # 单次请求 / one-shot request
```

- **首次配置 / First setup**：运行 `/provider`，选择 **Add provider…** 并按表单添加连接，再用 `/provider` 选中后发送提示；也可编辑 `~/.reirin/settings.json`（见[模型提供方](#模型提供方--model-providers)）。未配置提供方时 `reirin ask` 以非零退出并给出最小示例。在 shell 中用 `/help` 浏览命令。\
  Run `/provider`, choose **Add provider…**, follow the form, then select the connection with `/provider` before prompting; or edit `~/.reirin/settings.json` (see [Model Providers](#模型提供方--model-providers)). With no provider, `reirin ask` exits non-zero with a minimal example. Use `/help` inside the shell.
- **`reirin ask`**：提示可作参数，或无参数时经 stdin 传入；TTY 输出使用精简转录，重定向时输出原始 Markdown，进度与诊断写入 stderr。`--json` 的 `output` 为累积 Markdown，`final_output` 仅为最终回复，`usage` 汇总主代理 token（未报告为 `null`）。`--deadline <sec>` 在每步前注入客观剩余墙钟预算并同步约束 `ask_model`；`--closeout-audit` 在回合结束前（有工作区改动时）运行一次干净上下文的独立反例审计，仅在查实客观反例时触发一轮返工。\
  The prompt comes from arguments, or stdin when none are given; TTY output uses the minimal transcript, redirected output is raw Markdown, and progress and diagnostics go to stderr. With `--json`, `output` is accumulated Markdown, `final_output` only the final reply, and `usage` sums main-agent tokens (`null` when unreported). `--deadline <sec>` injects the remaining wall-clock budget before each step and bounds `ask_model`; `--closeout-audit` runs one clean-context counterexample audit before finishing when workspace files changed, triggering one repair pass only on a concrete counterexample.

| 命令 Command | 用途 | Purpose |
|---|---|---|
| `ask [options] [--] [prompt...]` | 单次非交互请求 | One noninteractive request |
| `acp [--auto\|--full-access] [--model <id>] [--log-file <path>]` | 经 stdio 提供 ACP 服务 | ACP server over stdio |
| `pr [--auto] [--create] [context]` / `issue ...` | 起草 PR 或 issue；`--create` 经 GitHub CLI 发布 | Draft a PR or issue; `--create` publishes via GitHub CLI |
| `provider <name>` / `provider add <name> ...` / `models [--json]` | 选择或添加提供方；列出模型 | Select or add a provider; list models |
| `status [--json]` / `doctor [--json]` / `permissions [--json]` | 运行配置；本地健康检查；权限模式与规则 | Runtime configuration; local health checks; permission mode and rules |
| `mcp add\|list [--connect]\|remove\|path\|auth\|logout\|trust ...` | 不开 shell 管理 MCP | Manage MCP without the shell |
| `sessions [--all] [--limit <1-100>] [--cursor <cursor>] [--json]` | 列出本工作区会话 | List workspace sessions |
| `session <last\|id> [--json]` / `session resume [last\|<id>]` / `session recover <id>` | 查看、恢复、修复会话 | Inspect, resume, recover sessions |
| `usage [--period <24h\|7d\|30d>] [--json]` | 本地 token 用量与花费（默认 30d） | Local token usage and spend (default 30d) |
| `workspace [list\|add PATH\|remove PATH\|clear] [--json]` | 额外工作区目录 | Additional workspace directories |
| `diagnostics [last\|<session-id>] [--json]` | 汇总本地 span 记录 | Summarize local span records |
| `replay <tape> [--frames] [--json] [--golden <path>] [--frames-dir <path>]` | 回放终端录制 | Replay a terminal recording |
| `update` / `daemon` / `remote` / `computer` | 见[自更新](#自更新--self-update)、[守护进程](#守护进程与客户端--daemon-and-clients)、[远程机器](#远程机器--remote-machines)、[Computer use](#computer-use) | See [Self-Update](#自更新--self-update), [Daemon](#守护进程与客户端--daemon-and-clients), [Remote Machines](#远程机器--remote-machines), [Computer use](#computer-use) |

## 交互使用 / Interactive Use

### 斜杠命令 / Slash Commands

| 命令 Command | 用途 | Purpose |
|---|---|---|
| `/help` | 列出命令与别名 | List commands and aliases |
| `/new` / `/resume` | 新会话（有后台 shell 时选择保留或停止）/ 恢复已保存会话（含 omp） | Fresh session (keep or stop background shells) / resume a saved session (omp included) |
| `/fork [entry-id]` | 把所选消息之前的历史复制为独立会话 | Copy history before a message into a new session |
| `/tree [entry-id\|label entry-id text\|unlabel entry-id\|recover [backup-id]]` | 浏览分支，恢复对话或工作区 | Browse branches, restore conversation or workspace |
| `/rename <title>` | 重命名会话 | Rename the session |
| `/provider` / `/login` | 选择或添加提供方 / [登录网关与设备管理](#登录与账号--sign-in-and-accounts) | Choose or add a provider / [gateway and device login](#登录与账号--sign-in-and-accounts) |
| `/usage` (`/cost`) / `/status` | 回合、token、模型与花费 / 运行配置 | Turns, tokens, models, spend / runtime configuration |
| `/review [focus]` | 审阅改动或最新答案 | Review changes or the latest answer |
| `/retro [Nh\|Nd\|pick]` | 回顾近期会话并提议指令修改 | Review recent sessions, propose instruction changes |
| `/plan [goal]` / `/comic [goal]` | 后台研究目标并提出计划 / 把会话画成漫画 | Research and propose a plan / turn the session into a comic, in the background |
| `/crew [--json]` | 观看代理工作的要塞视图 | Fortress view of working agents |
| `/image [path\|clear]` (`/img`) | 粘贴剪贴板图片、附加文件或清除 | Paste, attach, or clear images |
| `/model <id-or-query>` / `/fast` | 选择模型与推理强度 / 支持时切换 Fast mode | Choose model and effort / toggle Fast mode when supported |
| `/permissions [ask\|auto\|full-access\|reset]` | 选择允许行为 | Choose what reirin may do |
| `/allowlist [view [effective\|local\|user]\|[local\|user] add\|remove\|reset ...]` | 管理信任的命令、工具、URL | Manage trusted commands, tools, URLs |
| `/undo` / `/copy` / `/trace` | 撤销最近文件操作 / 复制最后回复 / 复制私有诊断 trace | Undo the latest file operation / copy last reply / copy a private trace |
| `/mcp [list\|resource\|prompt\|add\|remove\|path\|reload\|auth\|logout\|trust]` | 管理 MCP | Manage MCP |
| `/skills [list\|add\|install\|show\|create\|remove\|path]` | 管理技能；`$name` 加载，`!$name` 禁用本次请求 | Manage skills; `$name` loads, `!$name` forbids for this request |
| `/compact` | 手动压缩上下文 | Compact context now |
| `/settings [animations [off\|subtle\|full]]` | 浏览并修改设置 | Browse and change settings |
| `/sound [on\|off\|max]` | 提示音与终端响铃 | Sounds and terminal bells |
| `/workspace [list\|add PATH\|remove PATH\|clear]` | 额外工作区目录 | Additional workspace directories |
| `/computer [status [--probe]\|machines\|pair <name> [--code CODE]\|unpair <name>] [--json]` | [远程计算机代理](#命令--commands) | [Remote computer agents](#命令--commands) |
| `/version` / `/update` / `/quit` (`/exit`) | 版本 / 更新 / 退出 | Version / update / exit |

### 按键 / Keys

| 按键 Key | 空闲时 Idle | 回合运行时 While running |
|---|---|---|
| Enter, Ctrl+S | 提交 Submit | 排队引导，下一模型请求边界送达 Queue steering for the next request boundary |
| Ctrl+Q（Kitty: Ctrl+Enter） | 提交 Submit | 排队回合后追问，仅在根回合将结束时送达 Queue a follow-up sent only if the root would finish |
| Ctrl+B | 光标左移 Cursor left | 移入后台并开启新前台 Background the turn, start a new foreground |
| Ctrl+F / Alt+Enter, Shift+Enter | 光标右移 / 换行 Cursor right / newline | 同左 Same |
| Esc Esc | | 把排队消息按旧到新还原到草稿再中断 Restore queued messages to the draft, then interrupt |
| Ctrl+O / Ctrl+G / Ctrl+R | 完整转录 / 聚焦进度面板 / 预测下一条请求 Full transcript / focus panel / predict next prompt | 同左 Same |

- **排队 / Queues**：排队项显示为 `Steering  N` 与 `After turn  N`，二者都不做提示纠错；运行中空 Enter 无操作。\
  Queued entries show as `Steering  N` and `After turn  N`; neither is prompt-corrected, and an empty Enter while running does nothing.

### 转录与进度 / Transcript and Progress

- **布局 / Layout**：每条代理消息以 `●` 开头，工具调用以 `├`/`└` 树挂在其下，结算后显示 `✓` 或 `✗` 及简短原因。有清单的回合以 `✓ 3 steps`、`4/6 steps · 1 failed` 等摘要行结束，否则显示 `4s  118 tokens out  ~200 from you`（仅此处显示 token，缓存读写在提供方报告时追加）。终端渲染契约见 [STANDARD.md, Terminal Rendering](STANDARD.md#终端渲染--terminal-rendering)。\
  Each agent message starts with `●`; tool calls hang below as a `├`/`└` tree with `✓` or `✗` and a short reason. A turn with a checklist ends with a row such as `✓ 3 steps` or `4/6 steps · 1 failed`; otherwise `4s  118 tokens out  ~200 from you` (the only place tokens appear; cache read/write is appended when reported). Rendering contracts: [STANDARD.md, Terminal Rendering](STANDARD.md#终端渲染--terminal-rendering).
- **排版与图 / Wrapping and diagrams**：文字在合法断点换行（含任意两个 CJK 字符之间），正文最宽 100 列，代码、表格、图、diff 用全宽；过宽表格先收缩最宽列，任一列窄于表头或 16 列时改为每行一张卡片。围栏 `mermaid` 块渲染为终端图：`flowchart`/`graph`（TD、TB、LR、RL、BT）、`stateDiagram`/`stateDiagram-v2` 与时序图，上限 200 节点、64 KiB，不支持时回退为源码面板。\
  Prose wraps at legal breaks (including between any two CJK characters) at most 100 cells wide; code, tables, diagrams, and diffs use full width. Wide tables shrink the widest columns, becoming one card per row when a column would drop below its header or 16 cells. Fenced `mermaid` blocks render as terminal diagrams: `flowchart`/`graph` (TD, TB, LR, RL, BT), `stateDiagram`/`stateDiagram-v2`, and sequence diagrams, up to 200 nodes and 64 KiB; unsupported input falls back to the source panel.
- **状态行与状态带 / Status row and band**：输入框上方一行显示 `Planning`、`Thinking`、`Answering`、`Writing code`、`Waiting for agents` 或 `Running <target>`，加计划步、计时与 `esc esc to interrupt`。其下状态带每个运行中工具或子代理一行，最多 6 行（或终端高度的三分之一），溢出为 `… +N more`。完成的读取与搜索折叠为一行，如 `▸ Read 4 files, searched 2 times  1.2s`。\
  One row above the input shows `Planning`, `Thinking`, `Answering`, `Writing code`, `Waiting for agents`, or `Running <target>`, plus plan step, clock, and `esc esc to interrupt`. The band below lists one row per running tool or subagent, up to 6 rows (or a third of the height), then `… +N more`. Finished reads and searches fold into one row such as `▸ Read 4 files, searched 2 times  1.2s`.
- **进度面板 / Progress panel**：显示当前层及前后层的计划图，放不下时改为 `✓ a → ⠧ b ∥ ○ c` 链，最多 8 行。**Ctrl+G** 聚焦完整树（最高 60% 终端高度）：↑/↓ 或 k/j 移动，Enter/Space 折叠子代理，Esc 或 Ctrl+G 返回。回合结束时空输入框显示灰色的下一条请求猜测，Tab 或 Right 接受编辑，Enter 直接发送；**Ctrl+R** 按需预测，有草稿时只补全以草稿开头的后缀。\
  Shows the plan graph around the current layer, or a `✓ a → ⠧ b ∥ ○ c` chain when it does not fit; at most 8 rows. **Ctrl+G** focuses the full tree (up to 60% height): ↑/↓ or k/j move, Enter/Space fold subagents, Esc or Ctrl+G return. At turn end the empty composer shows a dim next-prompt guess: Tab or Right accepts it for editing, Enter sends it; **Ctrl+R** asks on demand and, with a draft, only offers a continuation of it.
- **Ctrl+O 完整转录 / Full transcript**：只读，含每个工具调用及输出，不影响草稿。↑/↓、PgUp/PgDn、Home/End、滚轮滚动；Tab/Shift+Tab 选择子代理或后台行，Enter 打开只读详情（运行中实时刷新），x 请求取消（`y` 确认），Esc 依次关闭确认、详情与查看器。页脚 `N background  ctrl+o` 计入后台根回合、运行中子代理与后台 shell。\
  Read-only, with every tool call and output; the draft is untouched. ↑/↓, PgUp/PgDn, Home/End, and the wheel scroll; Tab/Shift+Tab select a subagent or background row, Enter opens its live read-only detail, x asks to cancel (`y` confirms), Esc closes confirmation, detail, then the viewer. The footer `N background  ctrl+o` counts background roots, running subagents, and background shells.
- **Shell 会话 / Shell sessions**：超出 `yield_time_ms` 仍在运行的命令返回 `session_id`，用 `interact` 观察、`stop` 结束，并在 reirin 退出时清理；上限 300000 毫秒，显式传 `0` 立即返回快照不强制阻塞。`interact` 支持可选条件等待 `wait_for_text`（未读输出出现指定文本即提前返回）与 `wait_for_quiet_ms`（输出安静达指定毫秒数即返回），等待期间零模型调用。最多同时运行 64 个命令（满时报 `ExecutionCapacityExceeded`），保留最近 64 个未读完成输出（过期报 `ExecutionOutputExpired`）。若要让服务进程在 reirin 退出后继续运行，在 POSIX 上用 `shell.run` 传 `detach: true`，进程在独立会话启动、输出写入私有日志文件并返回 `pid` 与 `log`（不返回 `session_id`，与 `tty`、`timeout_ms` 互斥，Windows 不支持）。\
  A command still running after `yield_time_ms` returns a `session_id`; `interact` observes it, `stop` ends it, and reirin cleans it up on exit. Limits clamp to 300000 ms, and explicit `0` returns an immediate snapshot without forced waiting. `interact` accepts optional `wait_for_text` (return as soon as unread output contains the text) and `wait_for_quiet_ms` (return once output stays quiet for that many ms) with zero model calls while waiting. At most 64 commands run at once (`ExecutionCapacityExceeded`); the 64 newest unread finished outputs are kept (`ExecutionOutputExpired`). To leave a service running after reirin exits on POSIX, pass `detach: true` to `shell.run`: it starts in its own session with stdout and stderr going to a private log file and returns `pid` and `log` (no `session_id`, incompatible with `tty` and `timeout_ms`, unsupported on Windows).
- **异步进度条 / Async progress tracker**：异步进度追踪器只发布只读步骤依赖图供 UI 展示，不干预或强迫模型续推；模型自然收敛即结束回合。默认关闭，可通过配置档 `progress_tracker: true` 或 `/settings` → **Agent** → **Async progress tracker** 开启旁路 LLM 追踪（关闭时仍保留本地子代理委派行）。\
  The async progress tracker publishes a read-only dependency graph for UI display only and never forces turn continuation; turns end when the model finishes naturally. Off by default; enable the background LLM tracker with profile `progress_tracker: true` or `/settings` → **Agent** → **Async progress tracker** (local subagent delegation rows remain visible when off).

### 回合证据 / Turn Evidence

- **客观证据卡 / Objective card**：证据卡完全由宿主从配对的工具调用与结果重建，记录本轮实际执行的命令（退出码、是否位于最后一次编辑之后）与修改的文件。交互模式仅在 Ctrl+O 显示，`reirin ask` 文本模式打印到 stderr，`--json` 总含顶层 `evidence_card`（可为 `null`）。\
  The evidence card is rebuilt strictly by the host from paired tool calls and results, recording objective commands run (exit status and whether they ran after the last edit) and files changed. Interactive mode shows it only in Ctrl+O, text `reirin ask` prints it to stderr, and `--json` always has a top-level `evidence_card` (possibly `null`).

```json
{"done": null,
 "commands": [{"command": "zig build test", "exit": {"kind": "code", "code": 0}, "after_last_edit": true}],
 "files_changed": ["src/parser.zig"], "decisions": []}
```

### 子代理与后台回合 / Subagents and Background Turns

- **子代理生命周期 / Subagent lifecycle**：`run` 或首条 `message` 立即返回带 `child_id` 与 `work_id` 的待定确认，结果稍后以不可信的 `Subagent result` 提醒送达，父会话空闲时自动开启报告回合。每个父会话最多并发 32 个子任务，其余 FIFO 排队。根专属 `wait` 等待下一结果，`cancel` 停止某个子代理；中断根回合不取消子代理。内部契约见 [STANDARD.md, Subagents and Side Agents](STANDARD.md#子代理与旁路代理--subagents-and-side-agents)。\
  `run` or a first `message` returns a pending acknowledgement with `child_id` and `work_id`; outcomes arrive later as untrusted `Subagent result` reminders, and an idle parent gets an automatic report turn. Each parent runs at most 32 child jobs, the rest queue FIFO. Root-only `wait` waits for the next result and `cancel` stops a child; interrupting the root does not cancel children. Internals: [STANDARD.md, Subagents and Side Agents](STANDARD.md#子代理与旁路代理--subagents-and-side-agents).
- **子代理资源 / Subagent resources**：每个子代理只有一次生命，终止后不可复活。`snapshot`/`snapshots` 捕获并列出上下文，`fork` 从快照创建新子代理，`publish` 复制到本地 `~/.reirin/subagent-resources/`，`assets` 列出，`use` 按精确 `asset` 与 `version` 创建；`comment`/`comments` 与 `asset_comment`/`asset_comments` 存储不可信协作数据。快照是上下文，不是文件回滚或权限。\
  Each child has one life and cannot be revived. `snapshot`/`snapshots` capture and list context, `fork` creates a child from a snapshot, `publish` copies it into the local `~/.reirin/subagent-resources/`, `assets` lists it, `use` creates from an exact `asset` and `version`; `comment`/`comments` and `asset_comment`/`asset_comments` store untrusted collaboration data. Snapshots are context, not file rollback or authority.
- **后台回合 / Background turns**：**Ctrl+B** 把运行中的根回合移入后台；新前台从回合前历史加一条列出后台请求的主机提示开始。所有根回合共用工作区且无文件锁；有根回合在写时快照与恢复不可用。后台结果（原请求、结果类型、回复、显式提交的文件）在下一个前台请求前附加，空闲时自动开启报告回合。在 Ctrl+O 运行行按 x 并确认 `y` 取消单个后台；后台审批上的 Esc 只拒绝该请求；断开终端不取消托管回合。\
  **Ctrl+B** moves the running root to the background; the new foreground starts from pre-turn history plus a host note listing background requests. All roots share the workspace without file locking; snapshots and restore are unavailable while any root writes. A background result (request, typed outcome, reply, explicitly committed files) attaches before the next foreground request, or an idle report turn starts. Cancel one background with x and `y` on its Ctrl+O row; Esc on a background approval only denies that request; detaching a client does not cancel hosted roots.

### 分支与文件恢复 / Branches and File Restore

- **分支 / Branches**：会话保存所有分支。`/fork` 生成独立会话并把所选消息放回输入框；`/tree` 在同一会话中从任意条目继续，Tab 切换过滤，Left/Right 折叠，`/tree label <entry-id> <text>` 与 `/tree unlabel <entry-id>` 管理书签。完成回合原子追加到 `events.jsonl`，进行中回合检查点写入 `recovery.json`，崩溃后 `/resume` 恢复。\
  Sessions keep every branch. `/fork` makes an independent session and puts the chosen message back in the composer; `/tree` continues from any entry in the same session; Tab cycles filters, Left/Right fold, `/tree label <entry-id> <text>` and `/tree unlabel <entry-id>` bookmark. Completed turns append atomically to `events.jsonl`; active turns checkpoint into `recovery.json`, restored by `/resume` after a crash.
- **文件恢复 / File restore**：需开启 profile 专属 `file_snapshots`（默认 `false`，下回合生效）。在 `/tree` 选择 **Restore workspace files and continue**，输入 `STOPPED` 再输入 `RESTORE`；当前工作区先备份到 `~/.reirin/workspace-checkpoints/`，可用 `/tree recover <backup-id>` 还原。`RESTORE` 不授予权限：`ask` 与 `auto` 模式需允许 `edit`（如 `"permission": { "edit": { "*": "allow" } }`）。\
  Requires the profile-only `file_snapshots` (default `false`, applies next turn). In `/tree` choose **Restore workspace files and continue**, type `STOPPED`, then `RESTORE`; the workspace is first backed up under `~/.reirin/workspace-checkpoints/`, recoverable with `/tree recover <backup-id>`. `RESTORE` grants no permission: `ask` and `auto` modes need `edit` allowed (for example `"permission": { "edit": { "*": "allow" } }`).
- **不涉及 / Never touched**：`.git`、reirin 运行数据、被 Git 忽略的未跟踪路径（非 Git 工作区按 `.gitignore` 与 `.ignore`）、多硬链接文件、超过 64 MiB 的文件、超过 20,000 项或 256 MiB 的目录、工作区超过 100,000 项或 1 GiB 时最大的顶层目录、工作区外文件、进程与远端效果。\
  `.git`, reirin runtime data, Git-ignored untracked paths (`.gitignore` and `.ignore` outside Git), multi-link files, files over 64 MiB, directories over 20,000 entries or 256 MiB, the largest top-level directories past 100,000 entries or 1 GiB, files outside the workspace, processes, and remote effects.

### 代码工具模式 / Code Tool Mode

- **开启 / Enable**：profile 中设 `"tool_call_mode": "code"`（默认 `native`），`code_language` 选 `javascript`（默认）、`lua` 或 `python`；两者均为 profile 专属，也可在 `/settings` → **Agent** 修改，语言变更下回合生效。此模式只暴露一个原生工具 `code_action`（`{code: string, inputs?: object}`），也接受单个 `<reirin_code>...</reirin_code>` 文本块。内联转录隐藏源码只显示调用树，Ctrl+O 保留完整源码与输出。\
  Set `"tool_call_mode": "code"` (default `native`) and `code_language` to `javascript` (default), `lua`, or `python`; both are profile-only and editable under `/settings` → **Agent**; a language change applies next turn. Code mode exposes one native tool, `code_action` (`{code: string, inputs?: object}`), and also accepts one `<reirin_code>...</reirin_code>` block. The inline transcript hides source and shows the call tree; Ctrl+O keeps full source and output.
- **调用 / Calls**：代码通过 `tools.call` 惰性调用工具，读取结果时才执行，返回 `{ok, result}` 信封；先检查 `ok`，shell 结果再检查 `exit_code` 与 `timed_out`。引擎限制、每回合 `state` 周期与容量上限见[代码动作沙箱](#代码动作沙箱--code-action-sandboxes)。\
  Code calls tools lazily through `tools.call`, running when read and yielding `{ok, result}` envelopes; check `ok`, then shell `exit_code` and `timed_out`. Engine limits, per-turn `state`, and bounds are in [Code Action Sandboxes](#代码动作沙箱--code-action-sandboxes).

```javascript
const t = await tools.call("shell", {request: {action: "run", command: "make test"}});
if (!t.ok) return t;
if (t.result.timed_out || t.result.exit_code !== 0) return t.result.stdout.slice(-2000);
state.tests = "pass";
return "tests pass";
```

- **辅助 / Helpers**：`ask_model`（仅代码动作内，`prompt` ≤16 KiB，`input` ≤64 KiB，可选 JSON Schema `schema`）、`llm.filter(items, question)` 与 `llm.map(items, prompt, schema)`。profile 专属 `code_llm_model` 指定这些调用的模型（`provider/model`，未设置时跟随会话）；`speculation`（默认开）在流式响应中提前执行字面只读调用。\
  `ask_model` (code actions only; `prompt` ≤16 KiB, `input` ≤64 KiB, optional JSON Schema `schema`), `llm.filter(items, question)`, and `llm.map(items, prompt, schema)`. The profile-only `code_llm_model` picks their model (`provider/model`; unset follows the session); `speculation` (on by default) starts literal read-only calls while the response streams.

### Crew 视图 / Crew View

- **视图 / View**：`/crew` 打开只读全屏要塞，展示主代理、子代理与规划器；至少 86×24 显示要塞，40×10 显示前哨，更小显示提示；`TERM=dumb` 或无色终端使用文本列表。五页：**Fortress**、**Party**、**Quests**、**Hall**、**Cemetery**（每个结束的子代理一块墓碑）。`/crew --json` 打印进度快照。审批或提问出现时显示 `! waiting for your approval`，按 Enter、`q` 或 Esc 关闭后作答。内部契约见 [STANDARD.md, Crew](STANDARD.md#crew)。\
  `/crew` opens a read-only full-screen fortress of the main agent, subagents, and planner; 86×24 or larger shows the fortress, 40×10 an outpost, smaller a notice; `TERM=dumb` or no color uses a text list. Pages: **Fortress**, **Party**, **Quests**, **Hall**, **Cemetery** (one tombstone per finished child). `/crew --json` prints the progress snapshot. A pending approval shows `! waiting for your approval`; Enter, `q`, or Esc closes the view to answer. Internals: [STANDARD.md, Crew](STANDARD.md#crew).
- **按键 / Keys**：方向键或 `h` `j` `k` `l` 选择角色或墓碑；`n` 跳到下一个工作中角色；`f` 强制居中并跟随；`w` `a` `s` `d` 镜头跳四分之一视口并停止跟随；Enter/Space 详情；`?` 帮助；Tab、Shift+Tab 或 `1` 到 `5` 切换页面；Esc/Backspace 关闭详情或视图；`q`、Ctrl+C 关闭；Ctrl+L 重绘。\
  Arrows or `h` `j` `k` `l` select a character or tombstone; `n` jumps to the next working character; `f` recenters and follows; `w` `a` `s` `d` jump the camera a quarter viewport and stop following; Enter/Space detail; `?` help; Tab, Shift+Tab, or `1` to `5` switch pages; Esc/Backspace close detail or view; `q`, Ctrl+C close; Ctrl+L redraws.
- **XP**：仅来自 reirin 观测到的事实：修复测试 50、清单步完成 15、提交文件 2（每回合最多 10）、回合完成 10、批准授权 5。升到 L 级需 `100·(L−1) + 25·(L−1)·(L−2)` XP，上限 99 级。进度按工作区保存于 `~/.reirin/crew/<hex>.json`（0600）；不可读文件改名为 `<hex>.json.corrupt-<ms>` 并从 1 级重开。\
  XP comes only from facts reirin observed: test fixed 50, checklist step done 15, file committed 2 (at most 10 per turn), turn completed 10, approval granted 5. Level L needs `100·(L−1) + 25·(L−1)·(L−2)` XP, capped at 99. Progress is per workspace at `~/.reirin/crew/<hex>.json` (0600); an unreadable file is renamed `<hex>.json.corrupt-<ms>` and the level restarts at 1.

### 交互式可视化 / Interactive Visuals

- **统一工具与流式投影 / Tool and streaming**：代理既可通过 `visual` 工具（`create`、`update`、`patch`、`close`）生成跨端 Scene IR 视图，也可在单回合正文流中内联 `<reirin-visual>` 或 ```` ```reirin-visual ```` 块与 Markdown 段落混排。两种路径均会在流式生成阶段渐进解析已闭合子节点并原地投影（不泄露未闭合标签、JSON 或脚本源码），流式期间即可点击控件、切 Tab 与展开折叠，且后续流块与定稿时保留本地交互态。节点覆盖布局、数学公式（`math`，纯 Unicode 排版）、进度条（`progress`）、可排序筛选表格、结构化日志台、树、带行注解的代码与 diff、交互式依赖与状态机图、图表（柱/折线/面积/散点/热力图/时间线）、2D 矢量画布、带 `aspect_ratio`/`caption` 防跳动占位的图像与表单控件。大数据集通过 `data_sources` 绑定为创建时的不可变快照（`file` 须经 `read_file` 权限校验），筛选与聚合在宿主原生侧执行，不占用模型上下文；可选 L4 纯函数脚本在有界 QuickJS-ng 沙箱（8 MiB 堆、30 ms CPU、零 I/O）中响应本地交互，支持 `ctx.query` 查询快照、`ctx.shared`/`ctx.getShared`/`ctx.setShared`/`ctx.patchShared` 跨卡片共享状态联动，以及由宿主惰性驱动的 `tick_ms`（50–60000 ms）实时动画循环（支持暂停、倍速与无连接自动休眠）。\
  The agent creates, updates, patches by node id, and closes cross-client Scene IR views via the `visual` tool, or interleaves inline `<reirin-visual>` / ```` ```reirin-visual ```` blocks with Markdown prose in a single turn. Both paths progressively project closed scene subtrees in place while streaming (never leaking unclosed tags, broken JSON, or script source), allowing controls, tabs, and disclosures to stay interactive without losing state as chunks arrive or finalize. Nodes cover layouts, math formulas (`math`, rendered to clean Unicode), progress bars (`progress`), sortable/filterable tables, structured log views, trees, annotated code and diffs, interactive dependency/state graphs, charts (bar, line, area, scatter, heatmap, timeline), 2D vector canvases, images with `aspect_ratio`/`caption` layout-stable placeholders, and form controls. Large datasets bind at creation time as immutable snapshots via `data_sources` (`file` sources pass `read_file` permission checks) with native host querying outside model context; optional L4 pure-function scripts run in a bounded QuickJS-ng sandbox (8 MiB heap, 30 ms CPU, no I/O) with synchronous `ctx.query`, cross-visual shared state (`ctx.shared`/`ctx.getShared`/`ctx.setShared`/`ctx.patchShared`), and host-driven `tick_ms` (50 to 60000 ms) live animation ticks that pause cleanly and idle when no client is attached.
- **桌面端 / Desktop**：纯原生 `rune` 渲染，支持三种承载位：对话流内联卡片（Inline）、右侧检查器常驻工作台（Inspector Pinned）与可缩放平移的全宽画布（Fullscreen Canvas）。滑块拖动按 40 ms 节流实时派发联动，流式或定时动画卡片的控件交互省略过时版本号防丢点击，图像加载前按比例渲染骨架占位且点击可打开带缩放的全屏灯箱预览。动作提交以结构化 `visual_action` 触发回合且不清空输入框草稿；阻塞模式（`mode: "blocking"`）复用回合交互并屏蔽密码字段不落事件流。\
  The native `rune` desktop renders visuals in three surfaces: inline transcript cards, a pinned workbench in the inspector, and a zoomable/pannable full-screen canvas. Slider drags throttle live dispatches at 40 ms, controls on streaming or ticking visuals avoid stale-revision drops, images reserve aspect-ratio placeholders while loading and open a zoomable full-screen lightbox on click. Interactive submits send a structured `visual_action` without clearing the composer draft; blocking mode (`mode: "blocking"`) uses a turn interaction and never writes secret field values to session events.
- **终端 TUI 与 Stencil Tern TSP / Terminal TUI and TSP**：TUI 内联转录始终以纯字符、盒线与 Braille 渲染紧凑预览（含流式状态提示、公式 Unicode 排版、进度条与比例占位）；打开全屏交互查看器（快捷键或 `/visual [id]`）进入独占备用屏，支持键盘导航、`Tab` 切换焦点、`/` 过滤、`o`/`O` 排序与 `g` 在字符与位图模式间切换。Stencil Tern 终端通过 TSP 协议直接内联投影流式状态、公式、进度条、固定比例图片、原生矢量 SVG 与双向控件事件。启动时探测 Kitty Graphics 与 Sixel 能力（`TERM=dumb`/`linux` 与 `NO_COLOR` 自动跳过，`tmux` 下禁止裸 Kitty APC），不支持时优雅降级为 2×2 象限块或文本摘要。\
  The TUI inline transcript always stays pure characters, box drawing, and Braille (including streaming status cues, Unicode math, progress bars, and aspect-ratio placeholders); opening the interactive viewer (shortcut or `/visual [id]`) enters an exclusive alternate screen with keyboard navigation, `Tab` focus cycling, `/` filtering, `o`/`O` sorting, and `g` to toggle character versus raster rendering. Stencil Tern terminals project streaming status, math, progress bars, fixed-ratio images, native vector SVG, and two-way control events inline over TSP. Startup probes Kitty Graphics and Sixel (skipping `TERM=dumb`/`linux` and `NO_COLOR`, and withholding raw Kitty APC inside `tmux`), falling back to 2×2 quadrant blocks or text summaries.

## 守护进程与客户端 / Daemon and Clients

- **守护进程 / Daemon**：`reirin daemon` 是交互会话的长驻宿主，负责执行、持久化、共享草稿与待处理交互；TUI、桌面客户端与 `reirin acp` 在无守护进程时按需启动 `reirin daemon run`。多个客户端附加同一会话共享转录、草稿与交互；过期草稿返回 `draft_conflict`，冲突操作返回 `session_busy`。会话级授权只存于守护进程内存，`reirin daemon stop`、重启或 `/permissions reset` 清除。协议与客户端不变量见 [STANDARD.md, Desktop Client and Daemon Protocol](STANDARD.md#桌面客户端与守护进程协议--desktop-client-and-daemon-protocol)。\
  `reirin daemon` is the long-lived host owning execution, persistence, shared drafts, and pending interactions; the TUI, desktop client, and `reirin acp` start `reirin daemon run` on demand. Clients attached to one session share transcript, draft, and interactions; stale drafts return `draft_conflict`, conflicting operations `session_busy`. Session grants live only in daemon memory; `reirin daemon stop`, a reboot, or `/permissions reset` clears them. Protocol and client invariants: [STANDARD.md, Desktop Client and Daemon Protocol](STANDARD.md#桌面客户端与守护进程协议--desktop-client-and-daemon-protocol).

```bash
reirin daemon run                                 # 前台服务；已有则退出 0（stderr 为 TTY 时打印 pid）/ foreground; exits 0 if one already serves (prints pid on a TTY stderr)
reirin daemon status [--json]                     # 只连接现有守护进程，5 秒超时 / connect only, 5 s timeout
reirin daemon stop [--force] [--json]             # 有活动工作或其他客户端时以 daemon_busy 拒绝；--force 取消并停止 / refuses with daemon_busy while work or other clients are active; --force cancels and stops
reirin daemon autostart [on|off|status] [--json]  # 登录自启服务 / login startup service
```

- **运行时路径与退出 / Runtime paths and retirement**：Unix 上 `daemon.sock`、`daemon.lock`、`daemon.json` 位于 `/tmp/reirin-daemon-<uid>-<hex32>/`（macOS 为 `/private/tmp/...`），有效的 `XDG_RUNTIME_DIR` 时另服务并优先尝试 `$XDG_RUNTIME_DIR/reirin-daemon-<hex32>/`；目录 `0700`、套接字 `0600`。Windows 使用命名管道 `\\.\pipe\reirin-daemon-<hex16>`，状态在 `%USERPROFILE%\.reirin\daemon\`。会话存于 `~/.reirin/sessions/<session-id>/`。不带 `--force` 的 `reirin daemon stop` 在仍有活动回合、待处理交互或其他客户端连接时返回 `daemon_busy` 拒绝停止，`--force` 则取消活动工作并停止；停止时会向已连接客户端发送 `daemon_stopping` 通知，使客户端暂停而非自动重拉。连续一分钟无连接、回合、后台、待处理交互、保留工作、活动远程控制器或自启保活时守护进程退出。\
  On Unix, `daemon.sock`, `daemon.lock`, and `daemon.json` live in `/tmp/reirin-daemon-<uid>-<hex32>/` (`/private/tmp/...` on macOS), plus `$XDG_RUNTIME_DIR/reirin-daemon-<hex32>/` when valid, tried first; directories `0700`, sockets `0600`. Windows uses the named pipe `\\.\pipe\reirin-daemon-<hex16>` with state in `%USERPROFILE%\.reirin\daemon\`. Sessions live in `~/.reirin/sessions/<session-id>/`. Without `--force`, `reirin daemon stop` refuses with `daemon_busy` if turns, pending interactions, or other client connections are active; `--force` cancels active work and stops anyway. Stopping notifies connected clients (`daemon_stopping`) so they pause instead of auto-relaunching. The daemon exits after one continuous minute with no connections, turns, backgrounds, pending interactions, retained work, active remote controllers, or autostart keep-alive.

### 桌面客户端 / Desktop Client

```bash
cd desktop
cargo build --release -p reirin-desktop
cargo run --release -p reirin-desktop
```

- **定位 reirin / Locating reirin**：二进制为 `desktop/target/release/reirin-desktop`（Windows 加 `.exe`）；依次查找 `~/.reirin/desktop/settings.json`（Windows 为 `%USERPROFILE%\.reirin\desktop\settings.json`）中的 `reirin_path`、同目录的 `reirin`/`reirin.exe`、`PATH`。\
  The binary is `desktop/target/release/reirin-desktop` (`.exe` on Windows); it finds the Zig executable via `reirin_path` in `~/.reirin/desktop/settings.json` (`%USERPROFILE%\.reirin\desktop\settings.json` on Windows), then a sibling `reirin`/`reirin.exe`, then `PATH`.
- **功能 / Features**：界面支持 `en`、`zh`、`ja`，明暗外观默认跟随系统，动画遵循 **Animations** 与系统减弱动态。Cmd+K（macOS）或 Ctrl+K 打开命令面板；以 `/` 开头的提示按普通消息发送。支持多窗口标签、托盘或状态栏项、唤起快捷键、系统通知、拖放文件，以及完成、失败与关注提示音（Linux 需 `libcanberra.so.0`、PulseAudio 兼容服务与含 `bell-window-system` 的声音主题）。最小窗口 640×600 点。\
  The UI supports `en`, `zh`, `ja`; light and dark follow the system; motion follows **Animations** and OS reduced motion. Cmd+K (macOS) or Ctrl+K opens the palette; a prompt starting with `/` is sent as a message. It has multi-window tabs, tray or status item, summon shortcut, OS notifications, file drop, and completion, failure, and attention sounds (Linux needs `libcanberra.so.0`, a PulseAudio-compatible server, and a theme with `bell-window-system`). Minimum window 640×600 points.

## 模型提供方 / Model Providers

- **协议与鉴权 / Protocols and auth**：reirin 只使用 `~/.reirin/settings.json` 中 `"providers"` 下的连接，`protocol` 决定端点：`openai-chat-completions` → `{base_url}/chat/completions`；`openai-responses` → `{base_url}/responses`；`anthropic-messages` → `{base_url}/v1/messages`（模型列表 `{base_url}/v1/models`，末尾 `/v1` 被规范化去除）。`auth` 只描述头部：`{"type": "none"}`、`{"type": "bearer"}`（`Authorization: Bearer`）、`{"type": "x-api-key"}`。\
  reirin uses only connections under `"providers"` in `~/.reirin/settings.json`; `protocol` fixes the endpoint: `openai-chat-completions` → `{base_url}/chat/completions`; `openai-responses` → `{base_url}/responses`; `anthropic-messages` → `{base_url}/v1/messages` (models at `{base_url}/v1/models`; a trailing `/v1` is normalized away). `auth` describes the header only: `{"type": "none"}`, `{"type": "bearer"}` (`Authorization: Bearer`), `{"type": "x-api-key"}`.
- **密钥与代理 / Keys and proxy**：密钥从不写入 `settings.json`，存于 `~/.reirin/credentials.json`（0600，按连接名），由向导或 `--api-key-stdin` 写入；旧的 `auth.env` 字段需删除。出站请求遵循 `http_proxy`/`HTTP_PROXY`、`https_proxy`/`HTTPS_PROXY`（小写只要设置即优先，含空值）与逗号分隔的 `no_proxy`/`NO_PROXY`；localhost 不自动绕过，不支持 HTTPS 代理 URL。\
  Keys never go in `settings.json`; they live in `~/.reirin/credentials.json` (0600, keyed by connection), written by the wizard or `--api-key-stdin`; remove any old `auth.env` field. Requests honor `http_proxy`/`HTTP_PROXY`, `https_proxy`/`HTTPS_PROXY` (lowercase wins whenever set, even empty), and comma-separated `no_proxy`/`NO_PROXY`; localhost is not bypassed automatically and HTTPS proxy URLs are unsupported.

```jsonc
// ~/.reirin/settings.json
{
  "providers": {
    "luna": { "protocol": "openai-responses", "base_url": "https://<responses-endpoint>/v1", "auth": { "type": "bearer" } },
    "compatible": { "protocol": "openai-chat-completions", "base_url": "https://<chat-endpoint>/v1", "auth": { "type": "bearer" } },
    "claude": { "protocol": "anthropic-messages", "base_url": "https://<messages-endpoint>", "auth": { "type": "x-api-key" } }
  }
}
```

### 添加连接 / Adding a Connection

- **向导 / Wizard**：`/provider` → **Add provider…** 依次询问名称、协议、base URL、鉴权与密钥（以圆点显示），确认后验证模型列表并保存，不切换当前提供方；Esc 取消。桌面 Settings → Models & providers 使用同一流程。\
  `/provider` → **Add provider…** asks name, protocol, base URL, auth, and key (shown as bullets); confirming verifies the model list and saves without switching the current provider; Esc cancels. Desktop Settings → Models & providers uses the same flow.

```bash
reirin provider add local --protocol openai-chat-completions --base-url http://localhost:11434/v1 --auth none
printf '%s\n' "$MY_KEY" | reirin provider add luna --protocol anthropic-messages --base-url "https://<messages-endpoint>/v1" --auth x-api-key --api-key-stdin
reirin provider luna    # 选择连接 / select the connection
```

- **CLI 规则 / CLI rules**：`--protocol`、`--base-url`（HTTPS，回环主机可用 HTTP）、`--auth` 必填；`bearer` 与 `x-api-key` 需 `--api-key-stdin`（去掉一个末尾换行），`none` 不允许该参数；密钥从不接受为参数。无 `--model` 时用密钥拉取模型列表（最多等 10 秒 models.dev 元数据），优先协议原生厂商的最新带工具模型，保存到 `models.<provider>`；发现失败则不写入任何内容。`--json` 返回 `selection_changed: false`。添加从不覆盖已有 ID 或切换选择。\
  `--protocol`, `--base-url` (HTTPS, or HTTP for loopback), and `--auth` are required; `bearer` and `x-api-key` need `--api-key-stdin` (one trailing newline trimmed), `none` forbids it; keys are never arguments. Without `--model`, reirin fetches the model list (waiting up to 10 s for models.dev metadata), prefers the newest tool-capable model from the protocol's native vendor, and saves it under `models.<provider>`; a discovery failure writes nothing. `--json` returns `selection_changed: false`. Adding never replaces an ID or changes the selection.

### 提供方字段 / Provider Fields

| 键 Key | 说明 | Description |
|---|---|---|
| `tool_choice_mode` | `omit`（默认）或 `send` | `omit` (default) or `send` |
| `reviewer_model` | 该提供方的权限审查模型；缺省为当前模型 | Permission reviewer for this provider; defaults to the active model |
| `prompt_cache_key` | 默认 `true`；拒绝该字段的服务器设 `false`。开启时发送 `x-client-request-id`，`openai-responses` 另发 `session_id` 头 | Default `true`; set `false` for servers rejecting it. When on, sends `x-client-request-id`, plus a `session_id` header on `openai-responses` |
| `model_metadata.<id>` | `context_window`、`max_output_tokens`、`supports_tool_use`、`supports_vision`、`supports_fast_mode`、`reasoning_efforts` | Per-model capability metadata |

- **输出上限与 Fast mode / Output cap and Fast mode**：OpenAI 两种协议从不发送输出 token 上限；`anthropic-messages` 发送声明的 `max_output_tokens`，未声明时为 8192。Fast mode 仅当 `supports_fast_mode` 为 `true` 且协议为 `openai-responses` 时可用；通过 `/settings` 的 **Fast mode**、`/fast` 或 profile `fast_mode` 开启后，主回合请求发送 `service_tier: "priority"`，不保证更快。\
  The OpenAI protocols never send an output-token cap; `anthropic-messages` sends the declared `max_output_tokens`, or 8192. Fast mode is available only when `supports_fast_mode` is `true` on `openai-responses`; once enabled with **Fast mode** in `/settings`, `/fast`, or profile `fast_mode`, main-turn requests send `service_tier: "priority"`, with no speed guarantee.

```jsonc
{ "providers": { "<provider-id>": { "protocol": "openai-responses",
    "model_metadata": { "<model-id>": { "supports_fast_mode": true } } } } }
```

### 模型选择 / Model Selection

- **默认与切换 / Default and switching**：`model` 取 `"<provider-id>/<model-id>"`，首个 `/` 前为提供方，其余为模型 ID（可含 `/` 或 `:`，如 `"router/openai/gpt-4.1"`）；旧的 `:` 形式仍可读并在下次保存时改写。仅当前缀是已配置提供方名时才切换提供方，否则整串作为当前提供方的模型 ID。`/model` 列出所有提供方的模型（两个以上时 Tab 切换标签）并立即保存；运行中的回合保持原配置，下一根回合生效。\
  `model` takes `"<provider-id>/<model-id>"`: before the first `/` is the provider, the rest the model ID (may contain `/` or `:`, e.g. `"router/openai/gpt-4.1"`); the older `:` form is read and rewritten on next save. A prefix switches provider only when it names a configured provider; otherwise the whole value is a model ID on the current provider. `/model` lists every provider's models (Tab switches tabs with two or more) and saves at once; a running turn keeps its configuration and the next root uses the new one.
- **推理强度 / Effort**：`effort` 默认 `auto`（不发送推理字段）；可选 `none`、`minimal`、`low`、`medium`、`high`、`xhigh`、`max`，或 `model_metadata.<id>.reasoning_efforts` 列表（空列表表示无强度控制）。发送为 `reasoning.effort`（Responses）、`reasoning_effort`（Chat Completions）或带自适应思考的 `output_config.effort`（Messages，`minimal` 发为 `low`）。\
  `effort` defaults to `auto` (no reasoning field); choices are `none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`, or the model's `reasoning_efforts` list (empty means no effort control). It is sent as `reasoning.effort` (Responses), `reasoning_effort` (Chat Completions), or `output_config.effort` with adaptive thinking (Messages; `minimal` becomes `low`).

```jsonc
{ "model": "luna/gpt-5.6", "effort": "high",
  "search_model": "luna/gpt-5.6",        // 托管 web 搜索，仅 openai-responses 或 anthropic-messages / hosted web search
  "vision_model": "luna/vision-model",    // look 工具看图 / image inspection for the look tool
  "model_metadata": { "gpt-5.6": { "reasoning_efforts": ["low", "medium", "high"] }, "local-8b": { "reasoning_efforts": [] } } }
```

```bash
reirin --provider compatible --model general-chat
reirin ask --model claude/claude-sonnet-4-5 "review this change"
reirin ask --provider claude --model claude-sonnet-4-5 "review this change"
```

- **审查与代码模型 / Review and code models**：`auto` 权限模式下 `/settings` → **Review model** 选择安全审查模型，保存为 `review_model`（`provider/model`，**Default** 回退到 `reviewer_model` 或会话模型）；审查模型不可达时操作被挂起而非换模型重试。`code_llm_model` 使用同样语法，用于代码动作内的模型调用。\
  In `auto` permission mode, `/settings` → **Review model** picks the security reviewer, saved as `review_model` (`provider/model`; **Default** falls back to `reviewer_model` or the session model); an unreachable reviewer holds the action rather than retrying another model. `code_llm_model` uses the same syntax for model calls inside code actions.

### 提示纠错 / Prompt Correction

- **行为 / Behavior**：`"prompt_correction": true`（默认关）在回合开始前修正新交互提示的拼写、语法与技术名称，不改变含义、语气或语言；使用当前模型与强度，10 秒期限。斜杠命令、运行中引导、回合后追问、代码块与行内代码、不超过 6 列或单个词的回复不纠正。Esc 跳过；超时、失败或超过 35% 归一化编辑距离时发送原文并显示一行提示。用户行显示 `✎ Corrected N spots`，Ctrl+O 可看原文，Up 召回原始输入。\
  `"prompt_correction": true` (off by default) fixes spelling, grammar, and technical names in new interactive prompts before the turn, without changing meaning, tone, or language; it uses the current model and effort with a 10 s deadline. Slash commands, steering, follow-ups, code fences and spans, and replies of at most six columns or one token are never corrected. Esc skips; timeout, failure, or over 35% normalized edit distance sends the original with a one-line notice. The user row shows `✎ Corrected N spots`; Ctrl+O shows the original; Up recalls what you typed.

## 配置 / Configuration

### 优先级 / Precedence

1. `~/.reirin/settings.json` → `workspaces["<workspace_path>"]`：profile 工作区覆盖 / profile workspace overrides
2. `~/.reirin/settings.json` 顶层：profile 全局 / profile global settings
3. `<workspace>/.reirin.json`：提交到仓库的项目默认 / committed project defaults
4. 内置默认 / built-in defaults

- **CLI 与环境 / CLI and environment**：单次启动的 CLI 参数（如 `--model`、`--provider`）高于上述列表。reirin 不读取任何 `REIRIN_*` 环境变量；未设置语言时由 OS 区域（`LANG`、`LC_*`）决定。\
  Per-launch CLI flags such as `--model` and `--provider` sit above this list. reirin reads no `REIRIN_*` variable; the OS locale (`LANG`, `LC_*`) picks the language when no setting does.
- **`/settings`**：分类 Interface、Agent、Advanced、Remote、Project；←/→ 预览，Enter 保存，profile 变更即时写入。依赖行仅在父项启用时显示：Prompt correction（模型、强度）、Compaction 为 Image archive 时的 Overflow handling、Automatic compaction 下的 Compaction threshold、代码模式下的 Code language/Code model/Speculation、`auto` 权限下的 Review model/Review engine、Computer use 下的 Vendor computer tool/Hidden desktop；隐藏行的值保留。会话系统提示首次请求后固定，中途风格变更以主机提示追加。\
  Categories Interface, Agent, Advanced, Remote, Project; ←/→ preview, Enter saves profile changes at once. Dependent rows show only under an active parent: Prompt correction (model, effort), Overflow handling under Image archive compaction, Compaction threshold under Automatic compaction, Code language/Code model/Speculation in code mode, Review model/Review engine in `auto` mode, Vendor computer tool/Hidden desktop under Computer use; hidden values are kept. The session system prompt is fixed after the first request; mid-session style changes arrive as host notes.

### 项目设置 / Project Settings

- **项目安全键 / Project-safe keys**：`.reirin.json` 只接受下表四个键；任何 profile 键出现在项目中都会在解析前被忽略并给出诊断。`/settings` 的 **Project** 分类编辑当前工作区的 `.reirin.json`（`sandbox` 除外）；每行显示原始项目值与 `Effective: <value> (<source>)`，按上述优先级标明生效来源，更高来源存在时修改项目值不改变生效值。\
  `.reirin.json` accepts only the four keys below; any profile key there is ignored before parsing, with a diagnostic. `/settings` **Project** edits this workspace's `.reirin.json` (all but `sandbox`); each row shows the raw project value and `Effective: <value> (<source>)` naming the winning source by the precedence above, and a higher source stays effective when the project value changes.
- **unset 与安全写入 / unset and safe writes**：`unset` 只从 `.reirin.json` 删除该键并继承下一来源；对 `max_agent_steps` 而言 `unlimited` 显式存储 `0`。←/→ 预览、Enter 提交，切换行或分类丢弃未提交预览。写入保留未知键与嵌套 JSON 并原子替换；文件损坏、非对象或输入/输出超过 64 KiB 时拒绝写入，原文件不变，TUI 显示警告。\
  `unset` removes only that key from `.reirin.json` and inherits the next source; for `max_agent_steps`, `unlimited` stores an explicit `0`. ←/→ preview and Enter commits; moving to another row or category discards the preview. Writes preserve unknown keys and nested JSON and replace atomically; malformed, non-object, or over-64-KiB input/output is refused, the file stays unchanged, and the TUI warns.

| 键 Key | 说明 | Description |
|---|---|---|
| `max_agent_steps` | 非负整数，`0` 为不限（默认）；选项 `unset`、`unlimited`、25、50、100、200、500 | Nonnegative integer, `0` unlimited (default); options `unset`, `unlimited`, 25, 50, 100, 200, 500 |
| `max_tool_result_bytes` | 至少 1024，默认 64 KiB；选项 `unset`、16、32、64、128、256 KiB、1 MiB | At least 1024, default 64 KiB; options `unset`, 16, 32, 64, 128, 256 KiB, 1 MiB |
| `context` | `unset`、`off`、`on`；`on`（默认）收集并注入项目上下文 | `unset`, `off`, `on`; `on` (default) gathers and injects project context |
| `sandbox` | 沙箱后端（如 `none`）；full access 实际使用 `none` 但不改写保存值 | Sandbox backend (e.g. `none`); full access uses `none` without rewriting it |

### Profile 设置 / Profile Settings

以下键只在 `~/.reirin/settings.json`（顶层或 `workspaces["<workspace_path>"]`）生效。\
These keys apply only in `~/.reirin/settings.json` (top level or `workspaces["<workspace_path>"]`).

| 键 Key | 说明 | Description |
|---|---|---|
| `providers`, `provider`, `models` | 连接定义与选择（见[模型提供方](#模型提供方--model-providers)） | Connection definitions and selection (see [Model Providers](#模型提供方--model-providers)) |
| `model` / `effort` | `"<provider>/<model>"` 默认模型 / `auto`（默认）或命名强度 | Default model / `auto` (default) or a named effort |
| `fast_mode` | 布尔，默认 `false` | Boolean, default `false` |
| `review_model`, `review_engine` | 审查模型；引擎 `model`（默认）或 `cloud`（网关 `/v1/review`） | Reviewer model; engine `model` (default) or `cloud` (gateway `/v1/review`) |
| `search_model`, `vision_model` | 托管搜索与看图模型 | Hosted search and image-inspection models |
| `tool_call_mode` / `code_language` | `native`（默认）或 `code` / `javascript`（默认）、`lua`、`python` | `native` (default) or `code` / `javascript` (default), `lua`, `python` |
| `code_llm_model` / `speculation` | 代码动作内的模型（未设置跟随会话）/ 提前只读调用，默认 `true` | Code-action model (unset follows the session) / early read-only calls, default `true` |
| `computer_use`, `computer_virtual_desktop` | 计算机使用与 Windows 隐藏桌面，默认均 `false`（见 [Computer use](#启用--enabling)） | Computer use and Windows hidden desktop, both default `false` (see [Computer use](#启用--enabling)) |
| `computer_native_tools` | `"on"` 启用厂商计算机工具，默认关（见 [Computer use](#启用--enabling)） | `"on"` enables vendor computer tools, default off (see [Computer use](#启用--enabling)) |
| `cot_review` | 推理审查开关，默认 `false`（需网关登录） | Reasoning review toggle, default `false` (requires gateway login) |
| `progress_tracker` | 异步进度追踪器旁路代理开关，默认 `false` | Async progress tracker background side agent toggle, default `false` |
| `prompt_correction`, `session_search`, `file_snapshots` | 默认均 `false` | All default `false` |
| `reply_style` | 默认 `result_first`；未识别值回退默认 | Default `result_first`; unknown values fall back |
| `language` | `auto`（默认）、`en`、`zh`、`ja` | `auto` (default), `en`, `zh`, `ja` |
| `compaction` | `summary`（默认）、`handoff`、`snapcompact`、`buffer` | `summary` (default), `handoff`, `snapcompact`, `buffer` |
| `auto_compaction` | 主动压缩，默认 `true`；关闭仍保留溢出恢复 | Proactive compaction, default `true`; overflow recovery stays on |
| `compaction_trigger_k` | 触发阈值（千 token，`1` 到 `10000`），默认 `min(可用输入的 80%, 200k)` | Trigger in thousands of tokens (`1` to `10000`), default `min(80% of usable input, 200k)` |
| `snapcompact_overflow` | `summarize`（默认）或 `drop` | `summarize` (default) or `drop` |
| `theme` | 默认跟随终端；`reirin-dark`、`reirin-light` 或 `~/.reirin/themes/<name>.json` 的主题名 | Follows the terminal by default; `reirin-dark`, `reirin-light`, or a theme name from `~/.reirin/themes/<name>.json` |
| `animations` | `off`、`subtle`、`full`（默认）；旧值 `true`=`full`，`false`=`off` | `off`, `subtle`, `full` (default); legacy `true`=`full`, `false`=`off` |
| `update_check` | 自动更新检查，默认 `true` | Automatic update checks, default `true` |
| `telemetry.enabled`, `telemetry.content` | 元数据上传默认 `false`；内容属性默认 `false`（见[遥测](#遥测--telemetry)） | Metadata upload default `false`; content attributes default `false` (see [Telemetry](#遥测--telemetry)) |
| `remote_access` / `daemon_autostart` | 允许同账户设备控制本机，默认 `true` / 登录时后台启动，默认 `false` | Same-account device control, default `true` / start at login, default `false` |
| `prompt_history.enabled` | 保存提交的提示供历史使用，默认 `true` | Save submitted prompts for history, default `true` |
| `notifications.turn_end`, `.attention_required`, `.max` | 提示音（`/sound`）；前两项仅 macOS 默认开，`max` 默认关 | Sounds (`/sound`); the first two default on only on macOS, `max` off |
| `permission_mode` / `permission` | `ask`、`auto`（默认）、`full-access` / glob 通配权限规则 | `ask`, `auto` (default), `full-access` / glob-style permission rules |
| `gateway` | `{ "url": ... }` 网关地址 | Gateway URL |
| `context_limits` | 名称到字节数或 `off`，与 `--context-limit` 同名 | Name to bytes or `off`, same names as `--context-limit` |
| `additional_directories` | 额外工作区目录（`/workspace` 管理） | Additional workspace directories (managed by `/workspace`) |

- **上下文限额名 / Context limit names**：`skill_description_bytes`、`skill_catalog_bytes`、`skill_chunk_bytes`、`skill_file_bytes`、`mcp_description_bytes`、`mcp_search_result_bytes`、`mcp_server_instructions_bytes`、`mcp_selected_schema_bytes`、`project_instruction_file_bytes`、`project_instructions_total_bytes`、`image_adapter_output_bytes`。\
  These names are accepted by `context_limits` and `--context-limit`.

### 启动参数 / CLI Flags

| 参数 Flag | 说明 | Description |
|---|---|---|
| `--provider <name>` / `--model <id>` | 覆盖本次会话的提供方或模型；`<provider>/<model>` 同时选择提供方 | Override provider or model; `<provider>/<model>` also selects the provider |
| `--effort <level>` / `--fast`, `--no-fast` | 覆盖推理强度 / Fast mode | Override effort / Fast mode |
| `--reply-style <id>` / `--language <id>` | 覆盖回复风格 / 界面与回复语言 | Override reply style / interface and reply language |
| `--context-limit <spec>` | `name=bytes\|off`，可重复 | `name=bytes\|off`, repeatable |
| `--add-dir <path>` / `--no-additional-dirs` | 增加工作区目录（可重复）/ 忽略已保存目录 | Add a workspace directory (repeatable) / ignore saved ones |
| `-c` / `-r` / `--resume <last\|id>` | 恢复记住的会话 / 打开选择器 / 指定会话 | Resume remembered session / picker / specific session |
| `-h`, `--help` / `-v`, `--version` | 帮助 / 版本 | Help / version |
| `--log-level <debug\|info\|warn\|error>`, `--log-scopes <a,b,c>`, `--log-stderr`, `--telemetry-log <path>` | 本地日志控制（见[诊断](#健康检查与诊断--health-checks-and-diagnostics)） | Local logging controls (see [Diagnostics](#健康检查与诊断--health-checks-and-diagnostics)) |
| `--record <path>`, `--record-input`, `--debug-record`, `--debug-record-silent-banner` | 终端录制（`--record-input` 可能记录密钥；`--debug-record` 写入 `~/.reirin/recordings/`；见[录制与回放](#终端录制与回放--terminal-recording-and-replay)） | Terminal recording (`--record-input` can capture secrets; `--debug-record` writes `~/.reirin/recordings/`; see [Recording and Replay](#终端录制与回放--terminal-recording-and-replay)) |
| `--sync-updates <on\|off>`, `--no-open-browser`, `--bench`, `--auth-mode <local\|host-managed>` | 同步更新、MCP 授权不开浏览器、启动基准、凭据来源（默认 `local`） | Synchronized updates, no browser for MCP auth, startup benchmark, credential source (default `local`) |
| `--tsp <on\|off>`, `--record-tsp <path>` | 强制开启或关闭 Stencil Tern 原生表面协议（默认在支持 TSP 的终端自动启用，也可在 `~/.reirin/settings.json` 中配置 `"tsp": "auto"\|"on"\|"off"`）；`--record-tsp` 将 TSP 往返消息录为可供 `tern surface-play` 回放的 JSONL | Force Stencil Tern Surface Protocol (TSP) on or off (auto-probed by default, also configurable via `"tsp": "auto"\|"on"\|"off"` in `~/.reirin/settings.json`); `--record-tsp` records TSP traffic as JSONL playable with `tern surface-play` |

- **`reirin ask` 参数 / `ask` flags**：`--auto`、`--full-access`、`--model <id>`、`--effort <level>`、`--fast`/`--no-fast`、`--reply-style <id>`、`--language <id>`、`--image PATH`（可重复）、`--system TEXT`（只替换内置基础提示）、`--json`、`--quiet`、`--prompt-permissions`（stdin 为 TTY 时提示 Y/N）、`--no-save`、`--no-color`、`--resume <last|id>`、`--resume-id <id>`、`--continue-recovery`、`--`（其后全部为提示文本）。\
  One-run flags as listed; `--image PATH` repeats, `--system TEXT` replaces only the built-in base prompt, `--prompt-permissions` asks Y/N when stdin is a TTY, `--no-save` is incompatible with `--resume` and `--resume-id`, and everything after `--` is prompt text.

### 语言 / Language

- **解析 / Resolution**：`--language` 参数，然后 profile 工作区覆盖、profile 全局，最后 `auto`。`auto` 取首个非空 `LC_ALL`、`LC_MESSAGES`、`LANG`：`zh` 前缀为中文，`ja` 为日文，其余为英文。显式选择引导回复语言，`auto` 跟随消息语言。本地化只影响展示：用户、模型、工具与文件内容不翻译，JSON 输出与协议标识保持规范值，`--json` 时 stderr 仍本地化。\
  `--language`, then the profile workspace override, profile global, then `auto`. `auto` takes the first nonempty `LC_ALL`, `LC_MESSAGES`, `LANG`: `zh` prefix Chinese, `ja` Japanese, otherwise English. An explicit choice guides reply language; `auto` follows the message. Localization is presentation only: user, model, tool, and file content are never translated, JSON and protocol identifiers stay canonical, and stderr is localized even with `--json`.

### 回复风格 / Reply Style

| ID | 行为 | Behavior |
|---|---|---|
| `result_first` | 默认；结果先行，一段不超过三句 | Default; result first in one paragraph of at most three sentences |
| `explain` | 解释是什么与为什么，含一个示例、一个取舍与一个检查理解的问题 | What and why, one example, one tradeoff, one check question |
| `problems_only` | 先结论，再逐条列出问题及严重度与证据 | Verdict first, then each problem with severity and evidence |
| `compare` | 两到三个选项，各写收益、成本与可逆性，推荐一个，少于 120 词 | Two or three options with benefit, cost, reversibility; recommend one; under 120 words |
| `diagram_first` | 先给一张图或表，之后不超过两句 | One diagram or table first, then at most two sentences |

- **规则 / Rules**：长度限制只适用于常规汇报；失败、阻塞与未检查的工作始终如实报告。风格作为最后一条系统指令发送。\
  Length limits apply to routine reports; failures, blockers, and unchecked work are always reported accurately. The style is sent as the last system instruction.

### 上下文压缩 / Context Compaction

- **模式 / Modes**：`summary` 由模型总结旧历史；`handoff` 生成 `goal`、`position`、`dead_ends`、`files`、`next` 五个字段的接续说明；`snapcompact` 保留首个请求与近期回合原文，把中间历史渲染为最多 17 页 PNG（需原生视觉输入，否则文本历史改用 `summary`）；`buffer` 维护一份无固定 schema 的平面文本行缓冲，每次压缩仅通过行级补丁（`+`、`~N`、`-N`）原地覆写或增删并剥离行号后注入续跑上下文。`/compact` 随时手动压缩。压缩结果是有损生成记忆，重要细节应对照原始来源核实。长回合记忆契约见 [STANDARD.md, Long-Turn Memory](STANDARD.md#长回合记忆--long-turn-memory)。\
  `summary` has the model summarize older history; `handoff` writes a successor brief with `goal`, `position`, `dead_ends`, `files`, `next`; `snapcompact` keeps the first request and recent turns verbatim and renders the middle into up to 17 PNG pages (needs native vision; otherwise text history uses `summary`); `buffer` maintains an untyped flat line buffer updated incrementally with line patches (`+`, `~N`, `-N`) and injected with line numbers stripped. `/compact` compacts on demand. Output is lossy generated memory; verify important details against the source. Long-turn memory contracts: [STANDARD.md, Long-Turn Memory](STANDARD.md#长回合记忆--long-turn-memory).
- **预算与阈值 / Budgets and threshold**：文本交接为可用输入窗口的十分之一，上限 50,000 token；保留的近期回合为二十分之一，上限 16,000 token，最新一轮始终完整。图片超限时最旧部分被总结（`snapcompact_overflow: "drop"` 则丢弃并报告省略字节）。`/settings` 中 **Compaction threshold** 以千为单位输入（`120` 即 120k），空值重置。\
  A text handoff gets one tenth of the usable input window, capped at 50,000 tokens; retained recent turns one twentieth, capped at 16,000, always keeping the newest exchange whole. Past image limits the oldest part is summarized (or dropped with reported bytes under `snapcompact_overflow: "drop"`). In `/settings`, **Compaction threshold** takes thousands (`120` means 120k); an empty value resets it.

```json
{ "compaction": "handoff", "auto_compaction": true, "compaction_trigger_k": 120 }
```

### 外观 / Appearance

- **主题与状态行 / Theme and status line**：内置 `reirin-dark` 与 `reirin-light`，默认跟随终端明暗；**Interface** → **Theme** 选择 **Auto**、**Light**、**Dark**，或把 VS Code 格式主题放到 `~/.reirin/themes/<name>.json` 并设置 `theme`。状态行显示上下文用量与工作区，可用时含当前 Git 分支。\
  Ships `reirin-dark` and `reirin-light`, following the terminal by default; **Interface** → **Theme** offers **Auto**, **Light**, **Dark**, or drop a VS Code theme at `~/.reirin/themes/<name>.json` and set `theme`. The status line shows context usage and the workspace, with the current Git branch when available.
- **动画 / Animations**：`off` 使用静态 `·` 与 `▸`；`subtle` 有一个 Braille 旋转符、呼吸强调与 160 ms 的 `✓`/`✗` 停留；`full`（默认）另加标签扫光、360 ms 颜色沉降、进度条平滑增长与 120 ms 选择缓动。`/settings animations [off|subtle|full]` 直接设置，无参数时循环。`NO_COLOR` 或 `TERM=dumb` 跳过纯颜色效果，滚动缓冲区只接收最终静态文本。实现契约见 [STANDARD.md, Animation](STANDARD.md#动画--animation)。\
  `off` uses static `·` and `▸`; `subtle` adds one Braille spinner, accent breathing, and a 160 ms `✓`/`✗` hold; `full` (default) adds label sweeps, 360 ms color settling, smooth progress bars, and 120 ms selection easing. `/settings animations [off|subtle|full]` sets a level; bare, it cycles. `NO_COLOR` or `TERM=dumb` skips color-only effects; scrollback only receives final static text. Contracts: [STANDARD.md, Animation](STANDARD.md#动画--animation).

## Computer use

电脑操作为选择启用：在 Linux 与 macOS 本机，控制端通过 `0o600` 私有 Unix socket 按需拉起同目录 `reirin-computer serve-local` 并以保留机名 `local` 受控（保留独立的受保护窗口遮罩、`local/<app>` 权限与 15 秒看门狗释放）。发行包在 `reirin` 旁附带 `reirin-computer`。协议与安全契约见 [STANDARD.md, Computer use](STANDARD.md#computer-use)。\
Computer use is opt-in: on Linux and macOS hosts, the controller connects directly by launching sibling `reirin-computer serve-local` over a `0o600` private Unix socket under the reserved machine name `local` (preserving separate protected-window masking, `local/<app>` permissions, and 15-second watchdog release). Release packages include `reirin-computer` beside `reirin`. Protocol and security contracts: [STANDARD.md, Computer use](STANDARD.md#computer-use).

### 启用 / Enabling

| 键 Key | 说明 | Description |
|---|---|---|
| `computer_use` | 布尔，默认 `false`；`/settings` → **Agent** → **Computer use** | Boolean, default `false`; `/settings` → **Agent** → **Computer use** |
| `computer_virtual_desktop` | 布尔，默认 `false`；Windows 隐藏桌面（Computer use 的子项） | Boolean, default `false`; Windows hidden desktop (child of Computer use) |
| `computer_native_tools` | `"on"`/`"off"`（默认）；**Vendor computer tool**：受支持模型获得厂商电脑工具做像素操作，外加精简版 `desktop` | `"on"`/`"off"` (default); **Vendor computer tool**: supported models get the provider computer tool for pixels plus a reduced `desktop` |

三者都只能在配置档 `~/.reirin/settings.json` 设置，项目 `.reirin.json` 无法启用。开启后根会话（交互、`reirin ask`、ACP）提供 `desktop` 工具，子会话从不提供。\
All three are profile-only in `~/.reirin/settings.json`; project `.reirin.json` cannot enable them. When on, root sessions (interactive, `reirin ask`, ACP) get the `desktop` tool and child sessions never do.

### 命令 / Commands

| 命令 Command | 说明 | Description |
|---|---|---|
| `reirin computer status [--probe] [--json]` | 可用性；`--probe` 打开会话获取本机代理版本、平台、显示器与系统权限 | Availability; `--probe` opens a local session for helper version, platform, displays, and OS permissions |
| `reirin computer machines [--json]` | 列出可用本地目标 | List available local target |
| `/computer [machines\|status]` | 交互版；裸 `/computer` 显示状态 | Interactive form; bare `/computer` shows status |
| `reirin-computer serve-local` | 监听私有 Unix socket 的本地桌面代理（通常由 `reirin` 按需拉起） | Local desktop helper over a private Unix socket (normally launched on demand by `reirin`) |
| `reirin-computer serve` | stdio JSON-RPC 模式 | stdio JSON-RPC mode |

### 权限与安全 / Permissions and Safety

- **两类权限 / Two permissions**：`desktop(observe)` 覆盖场景数据、截图、无障碍树、窗口发现、光标与 `view` 裁剪；`desktop(input)` 覆盖输入、元素操作与 `launch`。厂商工具使用相同权限。\
  `desktop(observe)` covers scene data, screenshots, accessibility trees, window discovery, cursor, and `view` crops; `desktop(input)` covers input, element actions, and `launch`. Vendor tools use the same permissions.
- **授权目标 / Grant targets**：`local/<app>`，例如 `local/firefox` 或 `local/*`。代理在本机保护 reirin 终端（遮罩、排除、拒绝输入），`full-access` 下同样生效。\
  `local/<app>`, e.g. `local/firefox` or `local/*`. The helper protects reirin terminals on its machine (masked, excluded, no input), even in `full-access`.
- **停止 / Stopping**：控制端 Esc 取消批次并释放按住的输入；回合结束或 15 秒无协议帧也会释放。\
  Esc in the controller cancels the batch and releases held input; turn end or 15 seconds without protocol frames also release.

## 嵌入 / Embedding

reirin 可构建为原生二进制或 WebAssembly，宿主可提供网络、会话存储、配置、权限处理和终端 I/O。\
reirin builds as a native binary or WebAssembly; hosts can supply network transport, session storage, configuration, permission handling, and terminal I/O.

| 入口 Surface | 说明 | Use |
|---|---|---|
| `reirin acp [--auto\|--full-access] [--model <id>] [--log-file <path>]` | ACP stdio 桥接到守护进程并按需启动；权限参数只对本次启动有效 | Bridge ACP stdio to the daemon, starting it on demand; permission flags apply to that launch only |
| `createReirinAgent()` | JavaScript 宿主中的代理内核（原生插件或 `reirin-core.wasm`） | Agent core in a JavaScript host (native addon or `reirin-core.wasm`) |
| `createReirinTerminal()` | 嵌入交互终端（`reirin-term.wasm`） | Interactive terminal (`reirin-term.wasm`) |

### ACP 约定 / ACP Notes

- **保留工具 / Reserved tools**：启用协作编排时，ACP 根回合保留 `finish`，宿主工具不能覆盖该名称。\
  When orchestration is enabled, ACP root turns reserve `finish`; host tools cannot shadow it.
- **技能警告 / Skill warnings**：每条不同的技能发现警告以 `agent_message_chunk` 送达一次，包含被跳过的路径和原因。\
  Each distinct skill-discovery warning arrives once as an `agent_message_chunk` with the skipped path and cause.
- **证据卡 / Evidence card**：最终消息块之后、`session/prompt` 响应之前发送一次 `session_info_update`，其 `_meta.reirin.evidence_card` 为 `null` 或回合证据对象；客户端可忽略。\
  After the final message chunk and before the `session/prompt` response, exactly one `session_info_update` carries `_meta.reirin.evidence_card` (`null` or the turn evidence object); clients may ignore it.

### 实验性编排 / Experimental Orchestration

客户端在 `initialize` 中传 `"clientCapabilities": {"libreirin": {"orchestration": {"version": 1}}}` 协商；结果带 `_meta.reirin.orchestration = {"version":1}`。未知版本被忽略。协商后模型获得只读 `finish` 工具，任何权限模式下都无需批准。\
Negotiate with `"clientCapabilities": {"libreirin": {"orchestration": {"version": 1}}}` in `initialize`; the result carries `_meta.reirin.orchestration = {"version":1}`. Unknown versions are ignored. Negotiated connections give the model a read-only `finish` tool, allowed without approval in every mode.

- **`finish`**：`status` 为 `done`、`abandoned` 或 `handover`，`summary` 非空；`handover` 还需 `to` 与 `brief`。同一步中首个有效调用在该步完成后结束回合。TUI、`reirin ask` 和未协商 ACP 中不可用。\
  `status` is `done`, `abandoned`, or `handover`; `summary` is nonempty; `handover` also needs `to` and `brief`. The first valid call ends the turn after its step. Unavailable in the TUI, `reirin ask`, and non-negotiated ACP.
- **限额 / Limits**：`session/prompt` 可带 `_meta.reirin.orchestration` 的 `maxSteps`（覆盖本次 `max_agent_steps`）与 `deadlineMs`（从收到 prompt 计时），均为可选正整数。\
  `session/prompt` may carry `maxSteps` (overrides `max_agent_steps` for this prompt) and `deadlineMs` (from receipt) under `_meta.reirin.orchestration`, both optional positive integers.
- **结果 / Result**：响应在 `_meta.reirin.orchestration.result` 中给出 `outcome`（按优先级 `finished`、`deadline`、`cancelled`、`step_limit`、`error`、`no_finish`）、`finish`、`finalText`、`steps`、`toolCalls`、`changedFiles`（内置文件工具提交的工作区相对路径，排序去重，不含 shell 效果）。\
  The response adds `_meta.reirin.orchestration.result` with `outcome` (precedence `finished`, `deadline`, `cancelled`, `step_limit`, `error`, `no_finish`), `finish`, `finalText`, `steps`, `toolCalls`, and `changedFiles` (sorted, deduplicated workspace-relative paths committed by built-in file tools; shell effects excluded).

### JavaScript SDK（libreirin）/ JavaScript SDK (libreirin)

SDK 包在本仓库中为私有，不发布到 npm；已有注册表版本为独立发行。Node.js 优先使用原生插件并回退到 WebAssembly；浏览器使用 WebAssembly 加 JSPI。导入时不连接 MCP、不扫描技能、不启动进程、不读文件。\
The SDK package is private here and not published to npm; existing registry versions are separate releases. Node.js uses the native addon when available and falls back to WebAssembly; browsers use WebAssembly with JSPI. Importing performs no MCP connection, skill scan, process spawn, or file read.

```sh
zig build -Dwasm-surface=core                            # zig-out/bin/reirin-core.wasm
zig build -Dwasm-surface=term                            # zig-out/bin/reirin-term.wasm
zig build -Dnapi-surface=core -Doptimize=ReleaseSafe     # zig-out/lib/libreirin.node
node sdk/scripts/package-libreirin.mjs "$(mktemp -d)"    # 本地组装包 / assemble a local package
```

```js
import { createReirinAgent } from "libreirin";
const agent = await createReirinAgent({
  providers: { openai: { protocol: "openai-chat-completions", base_url: "https://api.openai.com/v1",
                         auth: { type: "bearer", env: "OPENAI_API_KEY" } } },
  model: "openai:gpt-4.1-mini",
  credentials: { OPENAI_API_KEY: process.env.OPENAI_API_KEY },
});
const turn = agent.prompt("Explain this project.");
for await (const event of turn) if (event.type === "text_delta") process.stdout.write(event.delta);
console.log(await turn.result); // { stopReason, usage }
await agent.close();
```

- **配置 / Options**：`providers` 的 `protocol` 为 `openai-chat-completions`、`openai-responses` 或 `anthropic-messages`，`auth` 为 `{type:"none"}` 或 `{type:"bearer"|"x-api-key", env:"<SLOT>"}`；`model` 为 `"<provider>:<model>"`；可选 `search_model`、`vision_model`、`effort`（不支持时报 `LIBREIRIN_UNSUPPORTED_EFFORT`）、`fast`（`LIBREIRIN_UNSUPPORTED_FAST`）、`instructions`（≤ 64 KiB，无隐藏基础提示）、`tools`、`backend`（`auto`、`native`、`wasm`）、`checkpoint`、`onEvent`。模型能力来自 `model_metadata`，不做目录请求。\
  `providers` take `protocol` (`openai-chat-completions`, `openai-responses`, `anthropic-messages`) and `auth` (`{type:"none"}` or `{type:"bearer"|"x-api-key", env:"<SLOT>"}`); `model` is `"<provider>:<model>"`; optional `search_model`, `vision_model`, `effort` (`LIBREIRIN_UNSUPPORTED_EFFORT` when unsupported), `fast` (`LIBREIRIN_UNSUPPORTED_FAST`), `instructions` (at most 64 KiB, no hidden base prompt), `tools`, `backend` (`auto`, `native`, `wasm`), `checkpoint`, `onEvent`. Capabilities come from `model_metadata`; no catalog requests.
- **回合 / Turns**：一次只运行一个顶层 prompt；事件为 `text_delta`、`reasoning_delta`、`tool_start`、`tool_end`、`user_message`，单一消费者，有背压（1 MiB 或 256 个事件），跳出迭代器即取消。`turn.steer(text)` 在下一个安全边界注入指导（每条 64 KiB，最多 64 条）。每个 prompt 最多 8 张图、每张 5 MiB base64、合计 8 MiB。`checkpoint()` 返回不透明字节（≤ 4 MiB），仅含历史和用量，只能用于新建代理。可传输失败时最多自动重试一次。\
  One top-level prompt at a time; events are `text_delta`, `reasoning_delta`, `tool_start`, `tool_end`, `user_message`, with one consumer and backpressure (1 MiB or 256 events); breaking the iterator cancels. `turn.steer(text)` adds guidance at the next safe boundary (64 KiB each, 64 queued). Up to 8 images per prompt, 5 MiB base64 each, 8 MiB total. `checkpoint()` returns opaque bytes (at most 4 MiB) with history and usage only, restorable only into a new agent. At most one automatic retry on retryable transport failure.
- **附加模块 / Modules**：`listModels({provider, credentials})` 请求一次模型列表；`libreirin/mcp` 的 `createMcpAdapter(client, {prefix, resources, prompts})` 接入宿主自有 MCP 客户端（最多 64 个工具）；`libreirin/skills` 与 `libreirin/skills/node` 的 `loadSkillFile` 加载 `SKILL.md`；`getBackendInfo({surface, backend})` 探测后端，返回 `native`、`wasm-jspi` 或 `unavailable` 及原因码（如 `LIBREIRIN_JSPI_UNAVAILABLE`）。CommonJS 可用 `require("libreirin")`。\
  `listModels({provider, credentials})` makes one model-list request; `createMcpAdapter(client, {prefix, resources, prompts})` from `libreirin/mcp` wraps a host-owned MCP client (up to 64 tools); `libreirin/skills` and `loadSkillFile` from `libreirin/skills/node` load `SKILL.md`; `getBackendInfo({surface, backend})` probes backends, returning `native`, `wasm-jspi`, or `unavailable` with reason codes (e.g. `LIBREIRIN_JSPI_UNAVAILABLE`). CommonJS can `require("libreirin")`.
- **终端 / Terminal**：浏览器中 `createReirinTerminal({terminal: xtermAdapter(term), providers, model, credentials})`，运行时提供 `interactive`、`exited`、`write`、`resize`、`abort`；可选 `configStore` 与 `promptHistoryStore` 回调持久化 `model`、`mode` 与输入历史。\
  In browsers, `createReirinTerminal({terminal: xtermAdapter(term), providers, model, credentials})`; the runtime exposes `interactive`, `exited`, `write`, `resize`, `abort`; optional `configStore` and `promptHistoryStore` callbacks persist `model`, `mode`, and composer history.
- **Next.js**：在 `runtime = "nodejs"` 的服务端路由中创建代理；原生插件支持 Next.js 15（webpack）和 16（webpack 或 Turbopack），无需 `serverExternalPackages`。standalone 追踪器排除 `.wasm`，显式 WebAssembly 需自行提供资源。\
  Create agents in a server route with `runtime = "nodejs"`; the native addon supports Next.js 15 (webpack) and 16 (webpack or Turbopack) without `serverExternalPackages`. The standalone tracer excludes `.wasm`, so explicit WebAssembly hosts must supply those assets.

### 兼容性 / Compatibility

- **JSPI**：浏览器 WebAssembly 需要支持 JSPI 的浏览器（Chrome 或 Edge 137+）；SDK 通过 `supportsJspi()` 做能力检测，不支持时报 `reirin WebAssembly requires JSPI (Chrome or Edge 137+)`，演示页显示不支持状态。\
  Browser WebAssembly needs a JSPI-capable browser (Chrome or Edge 137+); the SDK detects capability with `supportsJspi()` and otherwise throws `reirin WebAssembly requires JSPI (Chrome or Edge 137+)`, and demos show an unsupported state.
- **运行时 / Runtimes**：支持 Node.js 20+；部分 Node 版本的 WebAssembly 需 `--experimental-wasm-jspi`（SDK 测试使用 Node.js 24）。原生插件不需要 JSPI；Linux x64 与 arm64 插件需 glibc 2.34+。Bun 推荐 1.4.2（1.3.14 在 JSPI 恢复时可能崩溃）。\
  Node.js 20+ is supported; some Node versions need `--experimental-wasm-jspi` for WebAssembly (SDK tests use Node.js 24). The native addon needs no JSPI; Linux x64 and arm64 addons need glibc 2.34+. Bun 1.4.2 is recommended (1.3.14 can crash resuming through JSPI).

### 原生插件架构与安全 / Node-API Architecture and Security

- **架构 / Architecture**：`libreirin.node`（`src/napi_core_main.zig`）只是包裹现有 ACP 服务器的原生字节传输，不是第二套代理实现。`sdk/node.js` 选择后端，`createCore` 为每个运行时起一个 Zig 线程运行 `acp_server.runWithTransport()`，通过有界输入、输出与 fetch 队列和 JavaScript 交换换行分隔 JSON-RPC；provider 请求由 Node 的 `fetch` 执行。插件 ABI 版本为 `3`。\
  `libreirin.node` (`src/napi_core_main.zig`) is a native byte transport around the existing ACP server, not a second agent. `sdk/node.js` selects the backend; `createCore` starts one Zig thread per runtime running `acp_server.runWithTransport()`, exchanging newline-delimited JSON-RPC through bounded input, output, and fetch queues; provider requests run through Node `fetch`. The addon ABI version is `3`.
- **能力限制 / Capability profile**：禁用原生工具、ACP MCP、后台进程和密钥存储，文件与命令输出上限为零；模型拿不到原生工具，无法执行命令或读取工作区。新增能力需要类型化边界和权限审查。\
  Native tools, ACP MCP, background processes, and the secret store are disabled, with file and command output limits at zero; the model cannot run commands or read the workspace. New capabilities need a typed boundary and permission review.
- **密钥 / Secrets**：凭据只留在 JavaScript；内核只收到槽位名，Node 适配器在 `fetch` 时附加 `Authorization: Bearer` 或 `x-api-key`。provider 设置在 Zig 中按 `~/.reirin/settings.json` 同一校验器验证，拒绝带凭据、查询或片段的 `base_url`。\
  Credentials stay in JavaScript; the kernel sees only slot names and the Node adapter attaches `Authorization: Bearer` or `x-api-key` on `fetch`. Provider settings are validated in Zig with the same validator as `~/.reirin/settings.json`, rejecting `base_url` with credentials, queries, or fragments.
- **界限 / Bounds**：每进程至多 64 个运行时；输入与输出队列各 8 MiB，单条输出消息 64 MiB，provider 设置 1 MiB；输入溢出同步报 `LIBREIRIN_NATIVE_BACKPRESSURE`。句柄带 N-API 类型标记，关闭后操作报 `LIBREIRIN_NATIVE_CLOSED`。\
  At most 64 runtimes per process; input and output queues 8 MiB each, one output message 64 MiB, provider settings 1 MiB; input overflow fails synchronously with `LIBREIRIN_NATIVE_BACKPRESSURE`. Handles carry an N-API type tag; operations after close fail with `LIBREIRIN_NATIVE_CLOSED`.
- **信任边界 / Trust boundary**：`.node` 插件是进程内原生代码，N-API 不是沙箱。只自动选择打包的 `libreirin.<platform>-<arch>.node`（`linux-x64`、`linux-arm64`、`darwin-x64`、`darwin-arm64`）；显式传 `nativeAddon` 即选择执行该模块。`backend: "native"` 无兼容插件时失败（`LIBREIRIN_NATIVE_UNAVAILABLE`）。把 `nativeAddon` 与 `base_url` 视为可信宿主配置；不要在公开浏览器代码中嵌入长期凭据。\
  A `.node` addon is in-process native code; N-API is not a sandbox. Only packaged `libreirin.<platform>-<arch>.node` (`linux-x64`, `linux-arm64`, `darwin-x64`, `darwin-arm64`) is selected automatically; passing `nativeAddon` chooses to execute that module. `backend: "native"` fails closed (`LIBREIRIN_NATIVE_UNAVAILABLE`). Treat `nativeAddon` and `base_url` as trusted host configuration; never embed long-lived credentials in public browser code.

### 演示与示例 / Demos and Examples

- **本地演示 / Local demos**：先构建对应 wasm，再在本机以静态 HTTP 服务仓库根目录，打开 `/sdk/index.html`（核心）或 `/sdk/term-demo.html`（终端）；在 `localhost` 或 `127.0.0.1` 上页面会加载 `../zig-out/bin/reirin-core.wasm` 或 `../zig-out/bin/reirin-term.wasm`。演示可能使用本地存储的凭据，切勿打印或写入产物。\
  Build the matching wasm, serve the repository root over static HTTP locally, and open `/sdk/index.html` (core) or `/sdk/term-demo.html` (terminal); on `localhost` or `127.0.0.1` the pages load `../zig-out/bin/reirin-core.wasm` or `../zig-out/bin/reirin-term.wasm`. Demos may use a locally stored credential; never print it or write it into artifacts.

```sh
zig build -Dwasm-surface=term
python3 -m http.server 8000 --bind 127.0.0.1   # 任意静态服务器；打开 / any static server; open http://localhost:8000/sdk/term-demo.html
sdk_package_dir="$(mktemp -d)"
node sdk/scripts/package-term-demo.mjs "$sdk_package_dir"   # 打包静态终端演示（含 _headers 缓存规则）/ package the static terminal demo (with _headers cache rules)
```

- **示例 / Examples**：`examples/` 含 `node-chat`、`browser-agent`、`nextjs-agent`、`nuxt-agent`（Node.js 24，固定 libreirin 0.0.8）。服务端示例从 `.env.local` 读取 `REIRIN_PROVIDER_BASE_URL`、`REIRIN_PROVIDER_MODEL`（必填）、`REIRIN_PROVIDER_PROTOCOL`、`REIRIN_PROVIDER_API_KEY`；`npm install` 后 `npm run chat` 或 `npm run dev`。复制示例时保留 `shared/`。公开部署时密钥留在服务端，共享代码限制回复 512 个输出 token、请求体 32 KiB、prompt 2,000 字符，另需自行加限流与认证。\
  `examples/` holds `node-chat`, `browser-agent`, `nextjs-agent`, `nuxt-agent` (Node.js 24, pinned libreirin 0.0.8). Server examples read `REIRIN_PROVIDER_BASE_URL`, `REIRIN_PROVIDER_MODEL` (required), `REIRIN_PROVIDER_PROTOCOL`, `REIRIN_PROVIDER_API_KEY` from `.env.local`; after `npm install` run `npm run chat` or `npm run dev`. Keep `shared/` when copying. For public demos keep keys server-side; shared code caps replies at 512 output tokens, bodies at 32 KiB, prompts at 2,000 characters; add your own rate limiting and auth.

### 代码动作沙箱 / Code Action Sandboxes

代码模式（`tool_call_mode: "code"`）的动作在进程内受限引擎中运行，按 `code_language` 选择 `javascript`（QuickJS-ng）、`lua`（Lua 5.4.8）或 `python`（MicroPython）。它们不是权限边界或系统沙箱：所有外部效果都经 `tools.call` 和普通权限流程。\
Code mode (`tool_call_mode: "code"`) actions run in restricted in-process engines selected by `code_language`: `javascript` (QuickJS-ng), `lua` (Lua 5.4.8), or `python` (MicroPython). They are not a permission boundary or OS sandbox: every external effect goes through `tools.call` and ordinary permissions.

- **可用能力 / Available**：动作可传可选 JSON 对象参数 `inputs`（单次上限 256 KiB），在每步开始时以只读全局 `inputs` 暴露，便于结构化传参而不必手写大段字符串转义。JavaScript 有对象、数组、`RegExp`、`Date`、类型化数组、Math、Reflect、JSON、Map/Set、Promise 与 async/await，没有 `eval`、`Function`、`SharedArrayBuffer`、`Atomics`、定时器、模块或文件网络进程 API。Lua 只有基础库及 `string`、`table`、`math`、`utf8`，无 `load`、`require`、`os`、`io`、`debug`、`coroutine`。Python 禁止所有 import、`open`、`eval`、`exec`、`compile`。\
  Actions accept an optional JSON object `inputs` (up to 256 KiB), bound as the global `inputs` on each step so structured payloads avoid manual string escaping. JavaScript has objects, arrays, `RegExp`, `Date`, typed arrays, Math, Reflect, JSON, Map/Set, Promise, and async/await, without `eval`, `Function`, `SharedArrayBuffer`, `Atomics`, timers, modules, or file/network/process APIs. Lua has the base library plus `string`, `table`, `math`, `utf8`, without `load`, `require`, `os`, `io`, `debug`, `coroutine`. Python denies every import plus `open`, `eval`, `exec`, `compile`.
- **状态 / State**：每个回合一个内核，`state` 与全局变量在动作间保留，新回合清空；失败不回滚已做的修改。\
  One kernel per turn; `state` and globals persist between actions and reset each turn; failures keep mutations already made.
- **界限 / Bounds**：每个动作源码 64 KiB、日志 64 KiB、返回值与每个工具参数及结果 256 KiB、工具调用 64 次（每批至多 16）、活跃计算 1 秒（不含等待工具时间）；每个内核堆 64 MiB。展示给模型的日志加返回值合计 2 KiB 视图。支持 Linux 与 macOS 的 x86_64 和 aarch64。\
  Per action: 64 KiB source, 64 KiB logs, 256 KiB return value and each tool argument and result, 64 tool calls (at most 16 per batch), 1 second active compute (excluding tool waits); 64 MiB heap per kernel. The model sees logs plus return value in a 2 KiB view. Supported on Linux and macOS, x86_64 and aarch64.

## 诊断与安全 / Diagnostics and Security

### 健康检查与诊断 / Health Checks and Diagnostics

```bash
reirin doctor [--json]                          # 本地健康与预检 / local health and preflight checks
reirin diagnostics [last|<session-id>] [--json] # 汇总本地 span / summarize local spans
```

- **`reirin doctor`**：运行本地健康检查和预检；会话无法读取或有未完成更新时提示运行它，可恢复时用 `reirin session recover <id>`。\
  Runs local health and preflight checks; suggested when a saved session is unreadable or has an unfinished update; recover with `reirin session recover <id>` when possible.
- **`reirin diagnostics`**：按 span 名统计、按回合分解耗时并列出最慢 span；`last` 选当前工作区最新会话。只扫描当前 `telemetry.jsonl` 最新 32 MiB。\
  Totals by span name, per-turn timing, and slowest spans; `last` picks the latest session in this workspace. Scans only the newest 32 MiB of the current `telemetry.jsonl`.
- **`/trace`**：读取上一会话的关闭 span 树和本地工具诊断，在 `TMPDIR`（或 `/tmp`）写入 `reirin-trace-<timestamp>-<random>.md`（POSIX 下 0600）。\
  Reads the previous session's shutdown span tree and local tool diagnostics, writing `reirin-trace-<timestamp>-<random>.md` to `TMPDIR` (or `/tmp`), mode 0600 on POSIX.
- **日志参数 / Log flags**：`--log-stderr` 把日志打印为 `<ms> [scope] body`；`--log-scopes a,b` 按作用域过滤；`--log-level <debug|info|warn|error>`（默认 `info`）；`--telemetry-log <path>` 或 ACP `--log-file <path>` 指定显式文件。\
  `--log-stderr` prints logs as `<ms> [scope] body`; `--log-scopes a,b` filters by scope; `--log-level <debug|info|warn|error>` (default `info`); `--telemetry-log <path>` or ACP `--log-file <path>` sets an explicit file.

### 终端录制与回放 / Terminal Recording and Replay

渲染问题可录制为确定性二进制磁带，记录 reirin 写出的每个字节和每次尺寸变化，无需 TTY 即可回放，也可作为回归用 golden 文件。\
Rendering bugs can be recorded to a deterministic binary tape of every byte reirin writes and every resize; replay needs no TTY, and a golden file can serve as a regression test.

```bash
reirin --debug-record                          # 自动私有磁带存于 ~/.reirin/recordings/ / automatic private tape
reirin --debug-record --debug-record-silent-banner   # 录制提示不进内联记录（Ctrl+O 仍可见）/ keep the notice out of the inline transcript
reirin --record /tmp/bug.reirintape            # 指定路径 / exact destination
reirin replay /tmp/bug.reirintape [--frames] [--json] [--golden <path>] [--frames-dir <path>]
```

### 遥测 / Telemetry

| 键 Key | 默认 Default | 说明 | Description |
|---|---|---|---|
| `telemetry.content` | `false` | 允许在本地记录脱敏后的内容属性 | Allows masked content attributes in local logs |

- **范围 / Scope**：仅配置档可设（也可在 `/settings`），项目 `.reirin.json` 不能设置。遥测只写本地私有 JSONL 文件，不上传到远程服务。内容边界见 [STANDARD.md, Telemetry](STANDARD.md#遥测--telemetry)。\
  Profile-only (also in `/settings`); project `.reirin.json` cannot set it. Telemetry writes only to private local JSONL files and never uploads to a remote service. Content boundaries: [STANDARD.md, Telemetry](STANDARD.md#遥测--telemetry).
- **本地文件 / Local files**：已保存会话写 `~/.reirin/sessions/<session-id>/logs/telemetry.jsonl`，无保存目录时写 `~/.reirin/logs/telemetry.jsonl`（32 MiB 轮转一个 `.1` 备份）；崩溃记录 `~/.reirin/telemetry/crash/`；安装 id `~/.reirin/telemetry/install_id`。`reirin ask --no-save` 与只读报告命令不创建隐式遥测文件。\
  Saved sessions write `~/.reirin/sessions/<session-id>/logs/telemetry.jsonl`; sessions without a directory write `~/.reirin/logs/telemetry.jsonl` (rotates at 32 MiB to one `.1` backup); crash records `~/.reirin/telemetry/crash/`; install id `~/.reirin/telemetry/install_id`. `reirin ask --no-save` and read-only report commands create no implicit telemetry files.
- **删除 / Delete**：删除上述 `telemetry.jsonl`、`.1`、crash 文件及自定义日志路径即可清除本地数据（删除 `install_id` 会生成新标识）。\
  Delete the `telemetry.jsonl` files, `.1` backups, crash files, and any custom log paths to clear local data (removing `install_id` yields a new identifier).

### 发布构件 / Release Artifacts

- **构件 / Artifacts**：`nightly` 预发行版构建 `ReleaseSafe` 归档与 `SHA256SUMS`；目标列表、分卷规则与校验见[安装与更新 / Install and Update](#安装与更新--install-and-update)。\
  The `nightly` prerelease ships `ReleaseSafe` archives and `SHA256SUMS`; see [Install and Update](#安装与更新--install-and-update) for targets, split parts, and checksums.
- **验证范围 / Verification scope**：CI 只实际运行 macOS 产物；Linux 与 Windows 产物为交叉编译并审计归档，未在流水线中执行。\
  CI executes only the macOS products; Linux and Windows outputs are cross-compiled and archive-audited, never executed by the pipeline.

### 安全报告、许可与致谢 / Security, License, and Credits

- **漏洞报告 / Vulnerabilities**：请私下向维护者报告安全漏洞，不要公开提 issue。\
  Report security vulnerabilities privately to the maintainers instead of opening a public issue.
- **许可 / License**：本项目按 [LICENSE](LICENSE) 中的 Apache License 2.0 开源；第三方组件与衍生自 Vercel Labs `fx` 的既有版权及许可声明全文见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)，须随每个分发包提供。\
  This project is open source under the Apache License 2.0 in [LICENSE](LICENSE); third-party notices and attribution for prior Apache-2.0 portions derived from Vercel Labs `fx` are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), which must accompany every distributed package.
- **致谢 / Credits**：界面音效来自 [cuelume](https://github.com/Danilaa1/cuelume)。\
  Interface sounds by [cuelume](https://github.com/Danilaa1/cuelume).
