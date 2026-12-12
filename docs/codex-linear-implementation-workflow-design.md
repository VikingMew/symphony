---
title: Codex / Linear 代码实现工作流
genre: design
domain: [codex, linear]
status: current
language: zh-CN
updated: 2026-10-09
design_status: landed
---

# Codex / Linear 代码实现工作流

本文维护当前 worker `read -> workspace -> baseline -> code -> verify -> commit -> push -> PR ->
handoff -> required gates -> Linear writeback` 实现流。

## 目标与非目标

目标：

- 使用 Linear 指定的精确 `branchName` 完成实现、验证、commit 和 push。
- 让最新人工 comment/activity 控制返工范围。
- 通过 `handoff` 动态工具提交 final comment/result/references。
- 由 Symphony idempotently 创建或复用 GitHub PR，required gates 通过后再更新 Linear。

非目标：

- Codex 不负责初次 PR 创建，也不在 PR 创建前等待 review/checks。
- Symphony/Codex 不 approve 或 merge PR，不 push `HEAD` 到 default branch。
- 普通 Codex exit、max-turn exhaustion 和测试通过本身都不是完成信号。
- 不自动迁移旧状态中的运行中 issue。

## 状态入口和出口

```text
Ready -> In Progress -> Ready to Merge
                       | human changes requested
                       v
                    In Progress -> Ready to Merge
```

`Ready` dispatch 后，Symphony 在 Codex work 开始时转到 `In Progress`。实现 turn 只在 Codex
成功调用 `create_pull_request` 后显式调用 `handoff` 时提交完成 payload；该调用本身不更新 Linear。
`Worker.Executor` 先要求 captured payload，再运行 required gates，最后通过受限 backend 写入
`Ready to Merge`。
`Ready to Merge` 是人工等待状态，无 executable route。PR merge 后由 Linear automation 转到
`Done`。

## 实现步骤

### 1. 读取任务与人工反馈

在修改代码前调用 `linear_task_read(include_activity: true)`。读取 description、identifier、title、
`branchName`、comments 和 state changes。最新明确人工评论高于更早 description；冲突解释写进
workpad/comment。

实现 Codex 通过 `linear_task_read` 查找当前 issue 中首个非空行严格等于 `## Codex Workpad` 的评论并保存其 ID。
首次不存在时用 `linear_task_update(comment: ...)` 创建一条，保存返回的 comment id；
后续进度更新用 `linear_task_update(comment_id: ..., comment: ...)` 按保存的 ID 更新同一评论并保留标题，
维持一个持久 workpad。归属、标题校验或更新失败应处理 typed error 并重新读取，不能通过省略 ID
追加替代评论。工具边界与返回值以
[codex-linear-interaction-design.md](codex-linear-interaction-design.md#linear_task_update) 为准；
workpad 更新不替代最终 `handoff`。

### 2. 准备 workspace 和精确分支

普通任务中 Symphony 创建隔离 workspace，并在第一个 Codex turn 前校验 Linear `branchName`。运行时先 fetch
`project.default_branch`，把这次 fetch 的 remote-tracking ref 只解析一次为不可变 `base_sha`，再 checkout
精确 task branch。远端 branch 不存在时从 `base_sha` 创建；存在时保留原 `task_sha`，把精确
`base_sha` 以 merge-based history 合入。完成后同时验证 `task_sha` 与 `base_sha` 是 `HEAD` 祖先，且
remote-default ref 与 `HEAD` 的 merge base 精确等于 `base_sha`。任何准备失败都发生在 session/Codex
启动前并终止 run。

shallow history 隐藏共同祖先时，runtime 只 deepen default/task 显式 refspec，并在每次成功 deepen 后
先检查捕获 SHA 的 merge base；全局可见 commit 数不是进展门禁。完整历史仍无共同祖先时输出
`blocked / source_topology_invalid` 与 `merge_base_exhausted` evidence，保留两侧 ref、SHA、checkout depth
和 non-shallow 事实，并直接进入持久 blocker；其余 source preparation error 继续走 failed/retry。

每次 run 可能重建 workspace，因此有价值的进度必须 commit/push，不能只留在本地目录。

SSH execution 中 workspace 只存在于 worker；后续 PR handoff 不得要求 Symphony host 能访问该路径。

### 3. Baseline、实现和验证

冲突恢复指令优先于普通 pull/merge 指令。Codex 从原 task head 开始，先 fetch 并 rebase 到最新
配置的 PR base。结合本地冲突路径核对双方意图，仅解决明确的冲突。语义不明时保留进行中的
rebase，记录路径和疑点并停止交付。明确解决后运行门禁，用原 task SHA 作为显式 lease 推送
同一 Linear 分支，通过 `create_pull_request` 复用原 open PR，携新 proof 提交 `handoff`。
worker 门禁通过并完成回写后回到 `Ready to Merge`。语义冲突、门禁失败或交付失败分别保留
`semantic_conflict`、validation gate 或 `handoff_failed` 证据并转 `Blocked`，停止自动重派。

普通实现 prompt 明示 configured default branch，并固定 agent 顺序为：用 pull skill 同步该 branch、实现、
验证、commit/push。先运行与改动相关的 baseline/targeted checks，再做最小实现。遵循 repository `AGENTS.md`、spec、
格式、静态检查和测试约束。验证强度与风险相称；失败命令和原因进入 final result。

交付前必须按实际 diff 复核票面的 owning-design 声明。`lib/` 下行为代码或运行时配置语义变化必须
在同一变更同步 Feature Design Index 指向的 L3 owner 及 `docs/documentation-alignment.md` canonical
row。实际 diff 与票面 classification 不一致时，先修正 Linear description/work record 和文档范围。
当前无 owner 时，PR body 必须明示原因，并在同一 PR 新登记 L3 owner 或把 concern 归并到现有 owner；
“无 owner”不能作为跳过 design 同步的理由。

### 4. Commit 和 push

确认 branch 等于 Linear `branchName`，review diff，创建有意义的 commit。任何 `git push`
或 pull-request 操作前，先确认 prompt 指定的 `origin/<configured-default-branch>` 可比较，并以
`git diff --name-only origin/<configured-default-branch>...HEAD` 检查当前分支相对该 branch 的完整交付路径；不能只看 staged 或
working-tree diff。

若 issue description 首个非空行精确为 `交付路径:宿主 push`，或完整交付路径包含
`.github/workflows/**`、`.github/actions/**`、或其他已知会因 worker token 缺少 workflow
scope 被拒的路径，worker 不得 push、创建 PR、改 remote/protocol/credential，或把确定性
permission/workflow-scope 拒绝当瞬态错误重试。完成实现和允许的本地验证后，worker 在
workspace/repository 根生成一个 `<issue-identifier>.patch`，内容为 `git diff --binary
origin/<configured-default-branch>...HEAD` 的完整 binary-safe delivery diff；workpad 和 final references 记录
root-relative path，并标记 `需宿主 push`。若 ticket 必须以 push、PR、或依赖远端 branch 的
handoff 作为验收，worker 记录精确 blocker evidence，并走 persistent `blocking_decision` /
`Blocked` 流程。

worker executor 只在 implementation handoff 为空、worker payload 中 issue description 的首个非空行
精确等于 `交付路径:宿主 push`，且 workspace/repository 根存在精确
`<issue-identifier>.patch` 时，将本地 validation 之后的终态归为 `blocked`。validation 失败也保留该
终态，并把实际 gate 结果写入 summary。终态 handoff 证据只保留 root-relative patch path 与
`需宿主 push` marker。Codex 自报 blocked、只有 marker、只有 patch，或 permission/workflow-scope
detail 文本都不满足这个结构化判据。

无 host-push 命中时，worker push 同一 branch。worker host 需要 Git remote push auth。禁止把
feature result push 到 configured default branch。

### 5. 提交显式 handoff

Codex 的 `handoff` 动态工具调用必须包含：

- `comment`：`Completed`、`Validation`、`Deviations`、`Blockers`。
- `result`：同样四类结构化信息。
- `references`：至少 branch、commit 和 `create_pull_request` 返回的 PR URL/completion proof。

implementation Codex 不使用 `linear_task_update` 作为完成动作。`handoff` 接受只表示 payload 已被当前
turn 捕获，不表示 Linear 已更新。

初次实现不直接调用 `gh pr create`。Codex 按 [PR body contract](pull-request-body.md) 写 title/body
并调用受限 `create_pull_request`；`AgentRunner` 提供 backend-owned lookup/create boundary。
backend 以独立 Markdown 标题行识别 `#### Summary` 与 `#### Test Plan`，要求前者包含非空
bullet、后者包含非空 checkbox，并接受 `[ ]`、`[x]` 与 `[X]`。Summary 前与两个 required
section 之间可保留契约允许的上下文和可选 `#### Docs Drift Exemption`；正文仍须以唯一、精确的
`Fixes <issue identifier>` 独立行结束。缺少 section、空 section、条目形状、section 顺序、
placeholder 与 closing reference 分别返回 `invalid_pull_request_content` typed error；动态工具
error envelope 携带 field、section（适用时）、reason、offending value 与 expected shape。

若 PR 修改 repository split workflow package（`docs/examples/workflow.yml` 或
`docs/examples/profiles.yml`），PR Test Plan 只记录 merge 后由部署侧/宿主通过 Settings / Import
导入并分别保存 instance singleton 与目标 project slice，预期结果是 import validation 通过且保存后的
对应 durable scope 包含该 package 变更。worker 不执行 runtime import，不因缺少数据库连接而
block，也不声称 checked-in package 已经影响后续 dispatch。仓库 package 是示例与导入素材；不存在
`mix symphony.workflow.sync` 或 drift `--check` 契约。

若同一 worker/Codex session 留下成功的 `create_pull_request` 和 implementation
`linear_task_update`（target state 规范化后为 `Ready to Merge`）证据，却没有提交最终 worker-owned
`handoff` payload，executor 在本地 validation 后产出 `blocked` / `handoff_failed`。bounded evidence
要求成功 PR 事件包含 URL，并保留已提供的 branch、commit 与规范化 Linear target state；validation
失败仍是 `blocked` 并保留实际 gate 结果。未满足该证据对时，summary detail 记录缺失的事件或字段。
该分类只处理旧 prompt/contract mismatch 留下的同 turn 工具证据，不改变上面的当前完成顺序。没有
host-push 判据、没有完整 session evidence、也没有 handoff 的 implementation run 仍为
`missing_handoff` failed。

### 6. Worker gates 与 Linear writeback

PR backend 校验 identifier、branch/default/repository、remote branch，lookup exact PR，必要时 create。
Codex 提交 `handoff` 后，`Worker.Executor` 在运行 required gates 前要求 captured payload；缺失 payload
且未命中上述两种结构化 blocker 时返回 `missing_handoff`，所有 gates 保持 `not_run`。结构化 blocker
仍运行 gates 并保留结果；正常 handoff 只有 gates 通过后，executor 才把 comment/result/references
交给受限 Linear backend，并固定更新 `Ready to Merge`。PR 必须：

- repository 与配置/实际 remote identity 一致；
- base 是 `project.default_branch`；
- head 是精确 Linear `branchName`；
- title 包含 Linear identifier；
- body 包含精确 `Fixes <ID>`。

重复请求遇到 open PR 返回同一 URL。closed/merged PR 是 typed conflict。GitHub 失败时不执行任何
Linear completion write。

### 7. 人工 review 和返工

人只在 GitHub review/merge。需要修改时，把 Linear 从 `Ready to Merge` 移回 `In Progress` 并留下
comment。下一轮 Codex 读取该 activity，更新同一 branch/PR，重新验证、commit、push，再次显式请求
`Ready to Merge`。`create_pull_request` lookup 到同一 open PR 并复用且不覆盖人工正文；新建 PR
正文由 Codex 按 [PR body contract](pull-request-body.md) 提交。

## Failure Matrix

| Failure | Required behavior |
| --- | --- |
| Invalid/missing Linear branch | Typed failure; issue stays `In Progress` |
| Repository identity mismatch | Do not contact/create in a different repo |
| Remote branch missing | Do not create PR or update Linear completion |
| `gh` unavailable/unusable | Use REST only when environment token exists |
| No GitHub auth | Typed visible failure; no Linear completion writes |
| Existing closed/merged PR | Typed conflict; no duplicate PR |
| Missing captured `handoff` | Fail before required gates with `missing_handoff`; no Linear completion write |
| Required gate failure | No Linear completion write; structured missing-handoff blockers remain blocked with failed gate evidence |
| PR create race | Re-read exact tuple and reuse the open PR |
| Invalid PR body | Return a non-retryable `invalid_pull_request_content` envelope with the specific contract reason and expected shape |
| Linear comment/state failure | Visible typed failure; retry reuses existing PR |
| Host-push directive and root patch, but no handoff | Validate locally; block immediately with patch path and `需宿主 push` |
| PR and Ready-to-Merge update succeeded, but final handoff is missing | Block immediately with bounded completed-delivery evidence |
| Handoff missing without either structured evidence pair | Typed `missing_handoff` failure |
| Normal turn exit/max turns | Return control; no PR and no completion transition |

## 审计与验收

- phase event 证明 `PR started/completed` 发生在 Linear state transition 前，并携带 issue/session/run。
- test 证明 local/SSH workspace path 不参与 PR resolution。
- test 证明 open PR idempotency、REST fallback、redaction 和错误类型。
- dispatch/config test 证明 active states 只有 `Todo`、`Ready`、`In Progress`。
- repository audit 证明 runtime 不存在 backend feature merge 或 default-branch push 路径。
