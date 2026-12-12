---
title: Codex 与 Linear 交互行为设计
genre: design
domain: [codex, linear]
status: current
language: zh-CN
updated: 2026-10-08
design_status: landed
---

# Codex 与 Linear 交互行为设计

本文维护 Symphony 中 Codex、Linear 和 GitHub PR handoff 的当前行为契约。核心原则是：
Codex 可以提出受控任务更新，但不接触 Linear API Key；实现完成时，Symphony 必须先确认精确
GitHub PR 已打开，最后才把 Linear issue 移到人工等待状态。

## 目标

- Codex 读取当前 task detail、recent comments 和 activity，并把最新人工评论作为最高优先级范围。
- Codex 可以追加评论、结构化结果、引用和受控状态请求。
- Linear token、GraphQL 文档和 Authorization header 只存在于 Symphony 后端。
- worker 实现完成由显式 `handoff` 动态工具调用触发，不由普通 turn exit 或 max-turn exhaustion 推断。
- 初次 PR 由 Codex 调用受限 `create_pull_request` tool 请求；中心化 `AgentRunner` 独占其 backend、认证和 lookup/create 行为。
- GitHub/Linear automation 在 PR merge 后把 issue 移到 `Done`；Symphony 不执行 merge。

## 当前默认状态流

```text
Todo -> Refining -> Needs Refinement Review -> Ready -> In Progress
  -> Ready to Merge -> Done
```

- 可调度状态：`Todo`、`Ready`、`In Progress`。
- 人工等待状态：`Needs Refinement Review`、`Ready to Merge`。
- `Ready to Merge` 没有 executable route，Orchestrator 不领取它。
- 控制面按 [编排规范 §8.2.1](spec-orchestration.md#821-ready-to-merge-merge-conflict-reconciliation)
  复核交付 run、Linear 状态和两次同一 open PR 的确定冲突。仅支持以项目配置的默认分支为 base 的 PR。
  先持久化恢复事件，再请求回 `Ready`，每个 issue 和 PR 限一次。写入失败不发请求，Linear 返回错误时撤销该事件。
  普通领取再转 `In Progress`。不确定或暂不可用时不改状态、不计次、不写 blocker。
- 人工提出实现修改时使用 `Ready to Merge -> In Progress`。Codex 更新同一 Linear
  `branchName` 和同一 PR，重新验证后再次请求 `Ready to Merge`。
- `Done` 是默认流唯一成功终态；`Canceled`、`Cancelled`、`Duplicate` 保持取消终态。

## 信任与所有权边界

Codex 的 Linear task-scoped tools 只有两个：

- `linear_task_read`：读取当前 issue detail 和可选的 recent activity。
- `linear_task_update`：请求普通进度更新当前 issue 的允许字段。

implementation profile 还看到 `create_pull_request` 与 `handoff` 动态工具。前者确保精确 PR，后者只把
final comment/result/references 捕获到当前 worker turn；`handoff` 接受时不写 Linear。

不暴露 raw GraphQL；执行 worker 使用现有的 `LINEAR_API_KEY` 为这些请求认证，Codex 仍只能通过
task-scoped tools 操作当前 issue，不能操作其它 issue。中心化 `AgentRunner` 和 Panel writeback
边界使用 profile 的 `allowed_updates` 与 `workflow.allowed_transitions` 约束请求；execution
worker 的 task read/update handlers 只消费 task payload 中已解析的 policy 数据，不读取数据库中的
workflow settings。

实现交付的所有权如下：

- Codex：实现、测试、验证、commit，并 push 精确 Linear `branchName`；确保 PR 后通过 `handoff`
  提交 final comment/result/references。
- Symphony：校验 issue/repository/default/head，lookup-before-create，确保 open PR，捕获 handoff，
  required gates 通过后才执行 Linear comment/result/references 与 `Ready to Merge` 写入。
- Human/GitHub：review 和 merge。
- Linear GitHub integration：PR merged 后转到 `Done`。

## 默认 workflow policy

```yaml
tracker:
  active_states: ["Todo", "Ready", "In Progress"]
  terminal_states: ["Canceled", "Cancelled", "Duplicate", "Done"]

workflow:
  states:
    Refining: {profile: refinement}
    Ready: {profile: implementation}
    In Progress: {profile: implementation}
  human_review_states: ["Needs Refinement Review", "Ready to Merge"]
  allowed_transitions:
    - {from: Refining, to: Needs Refinement Review, actor: codex, profile: refinement}
    - {from: Ready, to: In Progress, actor: codex, profile: implementation}
    - {from: In Progress, to: Ready to Merge, actor: codex, profile: implementation}
    - {from: Ready to Merge, to: In Progress, actor: human, profile: implementation}

profiles:
  implementation:
    executor: {type: codex_agent}
    allowed_updates:
      description: false
      comment: true
      result: true
      target_states: ["In Progress", "Ready to Merge"]
```

运行时 authority 是 PostgreSQL 的 installation singleton 与每个 enabled project 的
project row + 最小 tracker/project workflow slice，经原子组合后发布。checked-in `workflow.yml` / `profiles.yml`
只是 combined package 示例和导入导出 artifact。

## 工具契约

### `linear_task_read`

实现 turn 开始时必须调用：

```json
{"include_activity": true, "activity_limit": 50}
```

返回当前 issue detail、comments 和 recent activity。最新明确人工评论覆盖更早 description；如果
两者冲突，Codex 在 workpad/comment 中记录解释后再编辑代码。

### `linear_task_update`

`linear_task_update` 只用于 profile 允许的普通进度更新，不是 worker implementation 的完成动作。
普通更新可传入非空字符串 `comment_id`，通过受限 `commentUpdate` 原地替换当前 issue 的 workpad。
后端在任何写入前分页读取当前 issue 的评论 ID 和正文。未知、跨 issue 或无法匹配的畸形 ID
返回 `linear_comment_not_found`。匹配 ID 后，已有正文的首个非空行必须严格等于 `## Codex Workpad`，
否则返回 `linear_comment_not_workpad`。新提交的正文不参与资格判断。
空字符串及非字符串返回 invalid-field error。归属查询失败时拒绝写入。
显式 ID 被拒绝或更新失败时绝不回退到 `commentCreate`。省略或传 null 才沿用追加路径：
组合 comment 与可选 Result / References JSON sections，跳过空正文，否则创建一条评论。
更新路径使用相同正文组合；空正文表示清空已有评论。返回的 `comment_update.operation`
区分 `created` 与 `updated`，并保留 success、comment id 和对应时间戳。
`LinearToolAudit` 保留操作结果与 ID，不记录 comment 参数正文；新查询/更新错误不回显原始响应。
reference_links、issue_update、requested_state 与完成 handoff 的既有语义保持一致。

完成 payload 由 `handoff` 动态工具接收：

```json
{
  "comment": "Completed: ...; Validation: ...; Deviations: None; Blockers: None",
  "result": {
    "completed": "...",
    "validation": "...",
    "deviations": "None",
    "blockers": ""
  },
  "references": {
    "branch": "exact-linear-branch",
    "commit": "<sha>",
    "pr_url": "https://github.com/acme/repo/pull/42",
    "pr_proof": "<same-session completion proof>"
  }
}
```

成功 handoff 的 `result.blockers` 规范值是空字符串。`handoff` 校验非空 comment/result/references、
精确 branch/commit，以及同一 session 的 PR URL/proof；接受结果固定报告 `linear_updated: false`。
execution worker 的 executor 随后运行 required gates，再把捕获的 payload 加上固定
`target_state: Ready to Merge` 交给受限 Linear backend，Panel writeback 仍是 policy gate。

## 原子实现 handoff

validation、commit、push 后，顺序固定：

1. Codex 按 [PR body contract](pull-request-body.md) 写 title/body 并调用 `create_pull_request`。
2. Backend 校验 Linear identifier、精确 `branchName`、configured default branch、GitHub repository
   identity，以及 remote head branch 存在。
3. 对精确 repository/base/head 查找 open PR。
4. 已有 open PR 则复用；否则创建 title 包含 Linear identifier、body 包含精确
   `Fixes <ID>` 的 PR。
5. Codex 将返回的 PR URL/proof 添加到 references，并调用 `handoff` 提交 final comment/result/references。
6. `Worker.Executor` 先要求该 captured payload；缺失时以 `missing_handoff` 在 gates 前失败。
7. required gates 通过后，executor 才经受限 backend 写入 payload 并更新 Linear
   `In Progress -> Ready to Merge`。

任何 branch/GitHub/auth/PR 失败都会返回 typed error，并让 issue 留在 `In Progress`。Linear
transition 失败也必须可见；此时 PR 已存在，重试会 idempotently 复用。

GitHub 主路径从实际 Symphony service environment 查找 `gh`，使用非交互、timeout-bounded 命令。
如果 `gh` 不可用或不可用且存在 `GH_TOKEN` / `GITHUB_TOKEN`，使用现有 Req/proxy stack 的 REST
fallback。closed/merged branch PR 是冲突，不创建含义不清的 duplicate。命令输出、错误和日志必须
redact token。

handoff 只依赖配置的 repository identity 和 GitHub remote state，不依赖 Symphony host 上存在
worker workspace，因此本地与 SSH worker 使用相同边界。

## 运行时出站代理

`RuntimeProxy` 统一管理 Symphony 进程对 Codex、Linear 和 GitHub 的出站 proxy 配置。它只读取当前
process environment 中的 `HTTP_PROXY`、`HTTPS_PROXY`、`ALL_PROXY`、`NO_PROXY` 及对应小写变量；
空值会被 trim 后忽略。该模块不管理 nginx/reverse proxy、TLS 终止、网络可达性，也不启动或健康检查
proxy 进程。

调用面有三类：

- Codex 本地 app-server port 启动时，`RuntimeProxy.port_env/0` 把非空 proxy env 转成 Port env。
- SSH/remote app-server 启动时，`RuntimeProxy.remote_exports/0` 生成 `export NAME=<escaped>` 片段，
  value 经 shell escaping 后拼入远端 launch command。
- Linear GraphQL client 和 GitHub PR REST fallback 使用 `RuntimeProxy.connect_options/2` 合并 Req
  connect options。

Req proxy 选择按请求 URL scheme 决定。`https` 请求优先 `HTTPS_PROXY`，再小写 `https_proxy`，
再 `ALL_PROXY` / `all_proxy`；`http` 请求优先 `HTTP_PROXY`，再小写 `http_proxy`，再
`ALL_PROXY` / `all_proxy`；其它 scheme 只使用 `ALL_PROXY` / `all_proxy`。proxy URL 仅接受
`http` 和 `https` scheme，缺少 host 或无法确定 port 时视为无效。无适用 proxy、proxy URL 无效、
或 `NO_PROXY` 命中时，`connect_options/2` 原样返回 caller 传入的 base options。

`NO_PROXY` / `no_proxy` 是逗号分隔列表；`*` 跳过所有 proxy，host 会大小写归一化并支持精确 host
或 domain suffix 命中。entry 前导 `.` 会被忽略，普通 `host:port` entry 会去掉 port 后比较；
复杂 bracket IPv6 entry 不扩展成额外 suffix 规则。proxy URL 带 userinfo 时，Req options 生成
`proxy-authorization: Basic <base64(userinfo)>`；诊断用 `redacted_proxy_env/0` 会把 userinfo 替换为
`[REDACTED]`，保留公开 proxy URL 不变。

## 审计与错误

通用字段、关联标识和 source ratchet 由
[Observability and Tool Error Design](observability-errors-design.md) 管理；本节只管理 restricted
tool envelope 和 `linear.tool_call` payload。

- `implementation_handoff` 记录 `started`、`completed`、`failed` phase event。
- event 包含 issue identifier/id、session id、run id、由 `params.callId` 得到的 `tool_call_id`；
  completed event 包含 PR URL、repo、base、head。
- 每次 Codex-side `linear_task_read`、`linear_task_update`、`linear_issue_create`、
  `create_pull_request` 和 `handoff` dynamic tool call 都写一个 `linear.tool_call` event，成功和
  失败都保留；中心化和 worker 路径使用同一 payload 与 audit delivery contract。
- `create_pull_request` 成功 audit result 只保留 bounded PR evidence（URL、repository、base、head、
  head OID 和 source）；`handoff` 成功 result 只保留 accepted/linear_updated。arguments、result 和
  error 经过统一 redaction，credential、token、secret 和 PR completion proof 永不进入 persisted payload。
- 失败 envelope 保留稳定的 `code`、boolean `retryable`、`message`、`operation`、`location`、
  `offending_value` 和 `expected_shape`。audit payload 直接把 `code` 复制到 `error.class` 与
  `error.code`，并复制 `retryable`；不得从 `message` 或 `reason` 文本推断分类。
- profile-policy rejection、GitHub typed error、Linear GraphQL/update failure和 persistence degradation
  都必须可见，不能静默转换成成功。
- attachment、comment 和 state update 仍写 task-tool audit；required gates 通过后的 Linear state update
  永远是 handoff writeback 的最后一步。

## Rollout 边界

应用代码不安装 Linear GitHub integration、不修改 team automation，也不 archive Linear state。
这些属于 operator rollout。安全顺序和现行操作清单由
[用户指南](user-guide.zh-CN.md)维护。

## 验收标准

- PR failure 时零 Linear completion writes。
- 重试已有 open PR 不 create duplicate。
- closed/merged PR、missing branch/auth、repository mismatch、CLI/API/Linear failure 都 typed 且可见。
- 普通 turn exit/max turns 不触发 handoff。
- `Ready to Merge` 不调度、不由 Symphony 移到 `Done`。
- Codex 环境、prompt、arguments、events 和日志不泄漏 Linear/GitHub token。
