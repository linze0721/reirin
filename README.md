```text
  ____  _____ ___ ____  ___ _   _
 |  _ \| ____|_ _|  _ \|_ _| \ | |
 | |_) |  _|  | || |_) || ||  \| |
 |  _ <| |___ | ||  _ < | || |\  |
 |_| \_\_____|___|_| \_\___|_| \_|

Tiny, embeddable, native coding agent.
Status: Experimental. Use at your own risk.
```

# reirin

[![CI](https://github.com/linze0721/reirin/actions/workflows/ci.yml/badge.svg)](https://github.com/linze0721/reirin/actions/workflows/ci.yml)

reirin 是用 Zig 0.16 编写、只依赖标准库的模型无关编码代理：`src/` 提供 `reirin` 命令行（交互式 shell、一次性 `reirin ask`、ACP 编辑器接入、本地守护进程）与 `reirin-computer` 本地桌面控制代理；`desktop/` 是 Rust 原生桌面客户端；`sdk/` 是 WASM 与 Node-API 嵌入包。项目以 Apache-2.0 协议开源。\
reirin is a model-agnostic coding agent written in Zig 0.16 on the standard library only: `src/` builds the `reirin` CLI (interactive shell, one-shot `reirin ask`, ACP editor clients, local daemon) and the `reirin-computer` local desktop agent; `desktop/` is the native Rust desktop client; `sdk/` holds the WASM and Node-API embedding packages. The project is open source under the Apache-2.0 license.

## 评测结果 / Benchmark

### DeepSWE v1.1

在 [DeepSWE](https://deepswe.datacurve.ai/) v1.1（113 项跨 Go、Python、TypeScript、JavaScript、Rust 的长周期开源工程任务）上，同一模型 [DeepSeek-V4.1-Flash-1214](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214) 使用 `reirin`（`high`，113/113 任务，0 报错）与官方模型卡公布的 `Claude Code` 基准对比如下：

On [DeepSWE](https://deepswe.datacurve.ai/) v1.1 (113 long-horizon software engineering tasks across Go, Python, TypeScript, JavaScript, and Rust), the same [DeepSeek-V4.1-Flash-1214](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214) model evaluated with `reirin` (`high`, 113/113 tasks, 0 errors) versus the official `Claude Code` results reported in the model card:

| Agent Harness | Effort | Pass@1 | E2E Wall Time / Task | Avg Input Tokens | KV Cache Hit | Avg Uncached Input | Avg Output Tokens | Avg Steps |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| **reirin** | **high** | **85.0% (96/113)** | **10.1m / 0.17h** (8.7m agent) | **4.59M** | **97.8%** | **100K** | **65.5K** | **77.0** |
| Official (Claude Code) | high | ~83.2% | ~19.1m (~0.32h) | — | — | — | — | — |
| Official (Claude Code) | max | ~82.9% | ~21.5m (~0.36h) | — | — | — | — | — |
| Official (Claude Code) | low | ~80.5% | ~14.3m (~0.24h) | — | — | — | — | — |

- **通过率 / Pass rate**：`reirin` 在 `high` 档达到 **85.0%（96/113）**，高于官方 `Claude Code` 峰值（`high` 约 **83.2%**，`max` 约 **82.9%**，高出约 **+1.8 个百分点**）。
- **端到端耗时 / E2E wall-clock time**：`reirin` 平均每题端到端 **10.1 分钟（0.17 小时）**，其中代理执行 **8.7 分钟**（中位数 8.1 分钟），相比官方 `Claude Code` 同档（`high` 约 **19.1 分钟**）提速约 **1.9x**，比 `max`（约 **21.5 分钟**）提速约 **2.1x**，甚至快于官方 `low` 档（约 **14.3 分钟**）。
- **Token 效率 / Token efficiency**：单题平均输入 **4.59M**、KV 缓存命中率 **97.8%**（未命中新输入仅 **100K/题**）、平均输出 **65.5K**（中位数 60.2K）、平均 **77.0 步**。

*注：官方 `DeepSeek-V4.1-Flash-1214` 的 DeepSWE v1.1 通过率与端到端耗时取自官方模型卡 Pareto 图（未公布单题 token 统计）；`reirin` 数据为同一 113 题集的评测结果。*\
*Note: Official `DeepSeek-V4.1-Flash-1214` DeepSWE v1.1 pass rate and E2E wall-clock time are read from the official model card Pareto chart (per-task token counts are not published there); `reirin` figures are evaluated on the same 113-task corpus.*

### FrontierHarness Eval v1.1

![FrontierHarness Eval v1.1 (DeepSeek-V4.1-Flash-1214): Pass Rate vs. Cost](benchmarks/results/frontier-harness-v1.1-deepseek-v4.1-flash-1214-pareto.png)

- **通过率 / Pass rate**：`reirin` 达到 **80.6%（50/62）**（TB2.1 **42/45 = 93.3%**，TB4 **8/17 = 47.1%**），高于榜单并列第 1 的 `Oh My Pi` 与 `KimiCode`（均为 **72.6%，45/62**，高出 **+8.1 个百分点**）。
- **成本与缓存 / Cost & cache**：全部 23 个 harness 均按实测 token 统一套 MiniMax Peak 美元挂牌价（\$0.30 / \$0.006 / \$1.20 per 1M tokens；Off-peak 为 0.5x）折算，`reirin` 单题均价 **\$0.142**（单次通过成本 **\$0.176**，Off-peak 为 **\$0.071/题**），KV 缓存命中率 **97.7%**，位于帕累托前沿顶端。

## 快速上手 / Quick Start

```sh
# 1. 构建 reirin 与 reirin-computer 到 zig-out/bin/ / Build into zig-out/bin/
zig build

# 2. 开发循环：快速层聚焦测试 / Dev loop: focused fast-tier tests
zig build test-fast -Dtest-filter=<text>

# 3. 完整 Zig 测试层（遵循 -Doptimize） / Full Zig test tier (honors -Doptimize)
zig build test

# 4. 用本检出的产物启动交互式 shell / Launch the interactive shell from this checkout
./zig-out/bin/reirin

# 5. 一次性提问，输出 JSON / One-shot prompt with JSON output
./zig-out/bin/reirin ask --json "summarize src/main.zig"

# 6. 确定性 E2E（TUI 用例需要 tmux） / Deterministic E2E (TUI files need tmux)
cd tests/e2e && bun install && bun test cli.test.ts

# 7. 构建计算机代理 / Build the computer agent
zig build computer-helper

# 8. 格式检查 / Format check
zig fmt --check src/
```

## 文档索引 / Docs

- [STANDARD.md](STANDARD.md) — 术语表、代码规范（含子系统契约）、开发流程与代码地图（[术语](STANDARD.md#术语--glossary)、[代码规范](STANDARD.md#代码规范--code-standard)、[开发流程](STANDARD.md#开发流程--dev-flow)、[代码地图](STANDARD.md#代码地图--code-map)）。\
  Glossary, code standard (including subsystem contracts), dev flow, and code map ([Glossary](STANDARD.md#术语--glossary), [Code Standard](STANDARD.md#代码规范--code-standard), [Dev Flow](STANDARD.md#开发流程--dev-flow), [Code Map](STANDARD.md#代码地图--code-map)).
- [HAND.md](HAND.md) — 用户手册：[安装与更新](HAND.md#安装与更新--install-and-update)、[快速开始](HAND.md#快速开始--get-started)、[交互使用](HAND.md#交互使用--interactive-use)、[守护进程与客户端](HAND.md#守护进程与客户端--daemon-and-clients)、[模型提供方](HAND.md#模型提供方--model-providers)、[配置](HAND.md#配置--configuration)、[Computer use](HAND.md#computer-use)、[嵌入](HAND.md#嵌入--embedding)、[诊断与安全](HAND.md#诊断与安全--diagnostics-and-security)。\
  Handbook: [Install and Update](HAND.md#安装与更新--install-and-update), [Get Started](HAND.md#快速开始--get-started), [Interactive Use](HAND.md#交互使用--interactive-use), [Daemon and Clients](HAND.md#守护进程与客户端--daemon-and-clients), [Model Providers](HAND.md#模型提供方--model-providers), [Configuration](HAND.md#配置--configuration), [Computer use](HAND.md#computer-use), [Embedding](HAND.md#嵌入--embedding), [Diagnostics and Security](HAND.md#诊断与安全--diagnostics-and-security).
- [AGENTS.md](AGENTS.md) — 编码代理在本仓库工作的规则。\
  Rules for coding agents working in this repository.
- [CHANGELOG.md](CHANGELOG.md) — 用户可见变更记录。\
  User-visible change log.

## 许可 / License

许可条款见 [LICENSE](LICENSE)，第三方声明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)，详见 [HAND.md, 安全报告、许可与致谢](HAND.md#安全报告许可与致谢--security-license-and-credits)。\
Terms are in [LICENSE](LICENSE) and third-party notices in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md); see [HAND.md, Security, License, and Credits](HAND.md#安全报告许可与致谢--security-license-and-credits).

## 友链 / Links

- [linux.do](https://linux.do)
