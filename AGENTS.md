# UTA

UTA（Unified Trading Agent）是面向 OpenAlice 与外部量化系统的事件驱动交易与行情中枢。本仓库是 UTA 的设计与实现仓库。

设计位于 `design/`，采用 SSoT 三层载体（LikeC4 结构、VDM-SL 契约盒子、Quint 行为接线）逐步建模，修改设计前先读取 `ssot` skill。

## 仓库规则

- 改文件前先 `git fetch origin` 与 `git status -sb`；保留他人未提交的改动，不 reset、不 stash、不覆盖。
- Secrets 不进任何跟踪文件、日志或 PR 正文。
