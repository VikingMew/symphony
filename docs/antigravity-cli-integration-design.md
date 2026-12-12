---
title: Antigravity CLI 可选执行后端调研
genre: design
domain: [execution, worker]
status: current
language: zh-CN
updated: 2026-12-12
design_status: proposed
---

# Antigravity CLI 可选执行后端调研

**推荐 headless NDJSON，仅单 issue PoC go，生产接入和切换默认值均 no-go，置信度中等。**
单轮试验最需要可观察的工具步骤、终态和总用量，H 给出了三者的样例。
但工具软拒绝也可能退出 0，且两条路线都缺少 Symphony 受限工具和交付证明的端到端证据。
若必须在长会话内逐次审批或取消当前轮并保留会话，优先改试 ACP，
前提是目标版本能完成权限往返、取消收尾并满足用量要求（A、E、P）。

本文只拥有候选后端的研究与后续建议。当前 [L4 Agent Runner](spec-agent-runner.md)
以目标 Codex app-server 协议为准，默认路径、部署和运行契约均不变。

## 证据索引

下文代号引用本表 URL 和版本，统一访问于 **2026-12-12**。unknown 表示对应页面
未固定版本或行为无证据。发布资产选取一个可复核的样本，滚动页面不能证明该构建支持所有特性。
未运行 agy，未使用账号。Google 的迁移方向（B）不能证明 Gemini CLI 协议兼容。

| 代号 | 官方来源 | 目标版本 |
| --- | --- | --- |
| H | [Headless](https://antigravity.google/docs/cli/headless) | CLI unknown，默认模式注明自 1.5.7 起 |
| R | [CLI reference](https://antigravity.google/docs/cli/reference) | CLI unknown，沙箱不可用行为注明 1.4.4+ |
| A | [agy acp](https://antigravity.google/docs/cli/acp) | CLI unknown |
| E | [Google ACP 完整指南](https://antigravity.google/docs/ide/extensions/acp/) | ACP 1，CLI unknown |
| P | ACP [初始化](https://agentclientprotocol.com/protocol/initialization) 与 [轮次](https://agentclientprotocol.com/protocol/prompt-turn) | ACP 1，具体修订 unknown |
| I | [安装与认证](https://antigravity.google/docs/install?tab=cli) | CLI unknown |
| S | [Unix 安装脚本](https://antigravity.google/cli/install.sh) | CLI unknown |
| G | [官方仓库](https://github.com/google-antigravity/antigravity-cli/tree/1.5.30) 与 [发布资产](https://github.com/google-antigravity/antigravity-cli/releases/tag/1.5.30) | CLI 1.5.30 |
| B | [Google Developers 迁移说明](https://developers.googleblog.com/en/an-important-update-transitioning-gemini-cli-to-antigravity-cli/) | CLI unknown |

## 1. 协议选择

| 维度 | headless（H、R） | ACP（A、E、P） |
| --- | --- | --- |
| 协议与漂移 | json 结束才输出，stream-json 逐行输出，schema 兼容承诺 unknown | stdio JSON-RPC，初始化协商版本和能力，Google 声明 v1，具体扩展集待测 |
| 认证 | CLI 登录或配置无交互身份（I） | 可复用登录，客户端可选认证方法 |
| 事件 | 步骤、文本增量、最终结果 | 会话更新、工具状态和请求响应，加载历史也可能有更新 |
| 审批 | 预设规则，不能现场回答 | 未被规则决定的请求暂停等待 |
| 会话 | 单次、指定恢复或双向流 | 长连接，可加载或恢复 |
| 取消 | 进程信号，中断状态可见性待测 | 有轮次取消协议，进程退出需另证 |
| 用量 | result 有累计值 | 可选上下文与成本更新，agy 实际发送 unknown |
| 错误 | status、error、stderr、退出码 | RPC 错误与正常响应的停止原因分开 |
| 打包 | 同一 agy（G），直接子进程 | 同一入口，另有 --process-per-session 选项 |
| 验证成本（判断） | 较低，逐行回放加进程测试 | 较高，需双向请求、能力、取消竞态和历史回放测试 |

**官方样例摘录，非实测。** H 单轮命令为
`agy -p "In one sentence, what is a git rebase?" --output-format stream-json`。
以下每行仅投影原样例的部分字段，不能作为完整报文夹具。

```jsonl
{"event":"init","init":{"permission_mode":"request-review"}}
{"event":"step_update","step_update":{"step_index":0,"state":"DONE","step_type":"user_input"}}
{"event":"result","result":{"status":"SUCCESS"}}
```

A、E 的命令为 `agy acp`。P 的事件序列摘录如下，仅表示方法与字段，
Google 页面未给目标构建完整帧、ID 或时序保证。题述 permission/request 对应的标准方法是
`session/request_permission`。

```text
client → agent   session/prompt
agent  → client  session/update      params.update.sessionUpdate = tool_call
agent  → client  session/request_permission
agent  → client  session/prompt 的响应  result.stopReason = end_turn
```

## 2. 认证矩阵

强表示官方直接说明，中表示将登录方式推到指定环境。均未在 Symphony 实测。

| 身份与来源 | 本地 | 容器或 worker | 远程 SSH |
| --- | --- | --- | --- |
| 个人 Google OAuth（I、G、E） | 浏览器授权，系统 keyring 复用，强 | 无缓存且无人操作时不可依赖，持久化 unknown | 本地浏览器打开远端授权 URL，ACP terminal-login 需客户端支持，强 |
| Gemini Enterprise / Google Cloud（I、E） | 业务登录并选择授权或项目，强 | 交互登录不适合自动 claim，改评估 ADC，组织许可 unknown | 浏览器 SSO 有文档，远端组织流程 unknown |
| Gemini API key（I、R、E） | CLI 设置 modelProvider 为 gemini 并提供 GEMINI_API_KEY，强 | 无账号会话，适合 CI，强 | 远端进程同样配置，中，E 推荐无浏览器时使用 |
| ADC（I、E） | 先建立项目 ADC，CLI 启用 AGY_ADC_AUTH=true，强 | 已提供有效 ADC 的企业自动化，强，具体工作负载身份 unknown | 远端须已有 ADC 和项目权限，中 |

无浏览器和 keyring 的普通试验首选 API key，前提是允许直连 Gemini API 且目标模型可用。
I 明确仅设置环境变量不够，启动也不能证明 key 有效。企业已有项目身份时优先 ADC。
E 的 ACP 方法 gemini-api-key 可从环境读 key，agent-platform 要求 ADC 和项目、区域配置。
不能把这两种方法等同于 CLI 自动选择，需分别验证。仅向执行进程提供身份，
日志、事件、工具参数、Panel 载荷和 Linear 均不得包含凭据或授权链接。

## 3. 事件与终态映射建议

以下映射用于后续试验观察。实际写入仍由 [失败分类](run-failure-classification-design.md)
和 worker 契约约束，PoC 不写 runs。H、E、P 的字段缺口不能靠匹配错误文本补齐。

| headless（H） | ACP（E、P） | Symphony 目标与 runs.failure_reason 候选 |
| --- | --- | --- |
| init 的 conversation_id、init.permission_mode | 创建会话返回的 sessionId | 关联 run、assignment 与会话，发 task.progress，保留实际模式 |
| step_update 的 step_index、state、text_delta | session/update 的 agent_message_chunk、tool_call、tool_call_update | 投影进度或工具状态，隔离历史回放。tool_info 仅取名称及错误类型，单工具失败不终结 run |
| 预授权或 stderr 软拒绝 | session/request_permission | 记录审批决定，PoC 只允许预定操作。拒绝后核验任务产物，不推断成功或自动写 blocked |
| result.usage，步骤也可能含 usage | usage_update 可选，窗口占用和成本 | 按会话累计值求差，步骤不重复计入。ACP 对等 token totals 和双方 rate-limit 窗口 unknown，缺失留空 |
| SUCCESS 加正常退出（单轮） | end_turn | 仅轮次完成。仍需交付证据和验证，完成时 reason 为空，缺必需交付为 contract_violation，门禁失败为 validation_failed |
| ERROR、INVALID | RPC 错误（如认证 -32000）、refusal | 有类型的执行失败考虑 runtime_failure，启动前缺执行环境才用 environment_unavailable |
| WAITING、RUNNING 或正常退出缺结果 | 缺 prompt 响应 | 不能确认完成，违反必需终态约定用 contract_violation，若耗尽等待预算用 budget_exhausted |
| CANCELED、INTERRUPTED | cancelled | 结合取消请求和停止证据，确认取消才用 cancelled，意外进程死亡用 worker_process_termination |

保留失败阶段、退出码、信号和会话关联作为有界 evidence。额度失败的稳定类型 unknown，
不借用 codex_upstream_capacity、codex_turn_failed 或历史分类 unknown。

## 4. 续轮与恢复

H 默认无上下文。相同 worker 可用 `--conversation` 指定前次 conversation_id，
`--continue` 取最近会话，并发 claim 时可能选错。H 的多轮例使用
`agy --input-format stream-json --output-format stream-json`，每行一个 user 事件，
一个 init，每轮一个 result。response 属于本轮，usage、num_turns 和时长按会话累计。
等待本轮结果后再写下一轮，关闭 stdin 会等待当前轮结束。E 支持 load 和 resume，
后者不重放历史。两者跨 worker 重启的存储依赖、跨进程计数基线、重复提交是否幂等均 unknown。
超时或崩溃后记录最后确认轮与工作区结果，交现有租约和重试流程处理，不假定重发无副作用。
单 claim 子进程足够，尚无独立 sidecar 的需求。

## 5. 权限与沙箱

H、R 中 `--mode` 覆盖 agentMode，可选 plan、accept-edits 或 auto。
自 1.5.7 起未设置时在可用环境默认 auto，否则 default。auto 依赖终端沙箱，
business/enterprise 不可用。toolPermission 有 request-review、strict、
proceed-in-sandbox 和 always-proceed 等策略，H 可通过 permissions.allow 预授权。
1.4.4+ 沙箱不可用时 `--sandbox` 无效，proceed-in-sandbox 按 request-review 处理。
H 无法获得批准会软拒绝，E 可暂停询问。两者都提供
`--dangerously-skip-permissions` 跳过审批（H、E），这不能证明 OS 隔离。
现有 worker 依赖外层隔离，Codex 的 danger-full-access 无直接映射。
PoC 应固定模式和所需工具规则，观察允许与拒绝各一次；业务策略和实际隔离兼容性 unknown。

## 6. 运行环境

G 的 1.5.30 发布物覆盖 Linux、macOS、Windows 的 x64 和 arm64。
Linux 有普通和 musl tar.gz，macOS 为 tar.gz，Windows 为 zip。
S 使用 curl 或 wget 和 tar，默认安装到 `$HOME/.local/bin/agy`。
这些是安装依赖，最低运行库、Windows 安装位置和额外工具依赖 unknown。
G 的 README 链接服务条款和隐私政策，该标签根目录未见 LICENSE，二进制再分发授权 unknown。

静态对照 [Dockerfile](../Dockerfile)、[Compose](../compose.yaml)、
[发布流程](../.github/workflows/publish-image.yml) 和 [worker 运维](execution-worker-operations.md)，
后续仅评估在 worker 按架构固定发布标签、资产及校验值，使用明确路径和可写会话目录。
Panel 无需安装。复用 RuntimeProxy 环境，按 I 的身份路线分别验证登录、模型 API 出口；
代理变量支持、完整域名、证书要求和无桌面启动均 unknown。升级需重新核对命令帮助、
模型列表并回放允许、拒绝、中断和用量样本。

## 7. 模型与额度

按 R 先用 `agy models` 和 `agy agents` 核对可选项，再记录并固定
`--model`、该模型支持的 `--effort` 和 `--agent`。H 的未知模型 JSON 示例退出 1、
status 为 ERROR，建议直接报告选择失败。ACP 和不同版本的等价错误 unknown。
H 可读 input_tokens、output_tokens、total_tokens，thinking_tokens 和 cache_read_tokens
分列，不叠加到 total。R 的 /credits 可看余额，useG1Credits 涉及超额后使用积分，
business 不可用。不能从 token 推算积分、剩余额度、重置时间或费用。
保留独立模型标识与用量来源，不写入现有 Codex 目录或 codex_totals。

## 8. 运行约束

每个有效 claim 在所属 workspace 启动一个受 worker 管理的子进程，绑定租约、进程和会话。
H 的 stdout 仅解码 NDJSON，诊断走 stderr。A、E 的 stdout 留给 RPC，stderr 内容 unknown。
分别消费两路输出，结构化日志仅留 issue、run、session、阶段、错误码和必要计数，
不转发原始提示、工具输出、环境或 stderr。H 的 --print-timeout 默认无限等待，
建议沿用外层启动、停滞和轮次预算。取消时 ACP 发 session/cancel，H 可试 SIGINT，
随后核实子进程和工具已停再报 task.cancelled。E 描述取消会结束工具调用并放弃待批请求，
实际进程树、信号响应和断流后的副作用 unknown。崩溃与租约失效沿用现有归属和清理逻辑。

## 9. Symphony 改动面

静态基线为 9f26b75。模块均在 SymphonyElixir 下。扩展 Codex.AppServer 能复用启动入口，
却会让 thread/start、turn/start 和 Codex 动态工具处理混入另一套帧与终态语义。
建议先做独立 agy 子进程与结果映射试验，验证通过后再提取会话启动、执行一轮、停止的共同边界。

| 现有 owner | 当前证据与可复用部分 | 后续最小变化 |
| --- | --- | --- |
| [执行运行时](execution-runtime-design.md) | AgentRunner 和 Worker.Executor 均直接调用 Codex.AppServer 的 start_session、run_turn、stop_session | 两处在相同会话边界选择实现，保留 workspace、验证和 handoff。另证 agy 如何调用受限工具并取得 PR 证明 |
| [工作流权威](workflow-config-authority-design.md) | Config.WorkflowContract 校验 executor.type，Orchestrator.DispatchPolicy 和 AgentRunner.Policy 判断 codex_agent、backend_action | 通过当前 PostgreSQL 快照和 Config 显式选择，协调校验、准入和模型选择，保持 Codex 默认 |
| [Panel 与 worker](worker-panel-decoupling-design.md) | Orchestrator.Events 构造 codex，Worker.ExecutionPayload 读取，Worker.Runtime 发 task.progress，Worker.EventWriter 持久化 | 载荷标明后端与选择参数，保留租约和事件 ID。将 Codex.Update 的累计差值与 Orchestrator 的 Codex 用量、限流投影分开 |
| [失败分类](run-failure-classification-design.md) | RunFailure 维护封闭词表，Worker.EventWriter 写终态字段 | 由适配器提供类型化原因和有限证据，经统一分类写入，不解析自由文本 |
| [可观测性](observability-errors-design.md) | 现有 JSON Lines、工具错误 envelope 和关联字段 | 保留关联与脱敏边界，区分工具调用、轮次与交付结果 |

## 决策门槛与路线

**已证实的限制**包括现有协议和载荷绑定 Codex、H 软拒绝仍可成功退出、R 的业务账号
auto 限制。前两项阻止直接换命令上线，第三项排除依赖 auto 的企业方案。
**待验证**包括版本漂移、ACP 能力和计量、沙箱实效、恢复与取消、受限工具桥接。
**产品与运维决策**包括是否需要实时审批、能否接受缺失限流数据、账号与计费归属、
数据使用条款和二进制分发许可。本文不决定采购、密钥托管或轮换。

| 阶段 | 进入前提 | 退出条件 | 非目标 |
| --- | --- | --- | --- |
| 本调研 | 有官方材料与仓库基线 | 登记 proposed owner，给出选择、证据和缺口 | 实现、迁移、运行时变更 |
| 单 issue PoC（另立任务） | 固定构建、允许的身份和一个独立工作区 | 一个 worker 手动执行一个可核验文件任务，对照允许与拒绝、未知模型、超时取消、续轮与重启，记录结果、用量差值和进程残留。无法证明时记录 no-go | 生产派发、写 Linear、真实交付或并发调度 |
| 可选后端（另立任务） | PoC 通过，审批、费用、授权与缺失指标策略明确 | 受限工具、验证、handoff、事件投影、失败分类及取消通过端到端验收，更新各 owner 和规范 | 修改默认值 |
| 默认策略评估（另立任务） | 可选路径有可比运行样本 | 对比完成率、成本、延迟、恢复和运维负担，记录保留或切换的决定 | 自动发布或替换 Codex |
