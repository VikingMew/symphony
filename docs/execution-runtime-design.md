---
title: External Execution Runtime Design
genre: design
domain: [worker, execution, validation]
status: current
language: en
updated: 2026-12-13
design_status: landed
---

# External execution runtime

The optional execution worker is a separately deployed, non-root execution plane. The Panel owns
Linear access, workflow/profile selection, prompt construction, dispatch, and the one active
in-memory assignment. The worker owns checkout, hooks, one Codex app-server turn, required gates,
PR handoff, bounded evidence, and cleanup.

`Worker.Executor` owns that pipeline and keeps its existing public evidence functions;
`Worker.Executor.DeliveryEvidence` owns the pure projection from successful restricted-tool audits
to implementation or refinement completion evidence.

The host-probe surface reuses this pipeline through `Worker.Executor.execute_prepared/5`. The
operator prepares the issue workspace and configures the allowlisted Codex app-server launcher;
the probe verifies both before entering the executor. Prepared execution uses the verified host
workspace as cwd, replaces the assignment Codex command with that launcher, and skips checkout,
source preparation, setup commands, and lifecycle hooks. It retains the existing app-server
initialize/thread/turn handshake, restricted task tools, required gates, handoff capture, and
bounded terminal summary. Host startup context is bounded before logging so an operator launcher
or absolute workspace path is not copied into failure evidence.

A missing workspace or launcher detected before a child exists produces
`environment_unavailable`. An exit after the launcher has spawned, or failure during the Codex
startup handshake, produces `runtime_failure`. Gate, handoff, cancellation, and Codex turn failure
classification continue through the existing executor and Panel contracts. The host probe does
not clone, fetch, install, create, switch, repair, or clean the operator-prepared workspace.

In the current containerized worker deployment, the worker container is the execution isolation
boundary. Worker-internal Codex turns do not depend on a nested bubblewrap user namespace; the
checked-in import package therefore carries `thread_sandbox: "danger-full-access"` and
`turn_sandbox_policy.type: "dangerFullAccess"` for that deployment shape. The container boundary is
kept by Compose and image policy, not by relaxing host seccomp or adding container-engine access
inside the worker.

The checked-in `compose.host-override.yaml` makes the execution worker credential boundary
explicit. The existing `execution_worker_codex` named volume remains mounted at
`/home/symphony/.codex` for Codex configuration, logs, and session data. A deeper bind mount maps
the existing host `auth.json` named by the required
`SYMPHONY_EXECUTION_WORKER_CODEX_AUTH_FILE` parameter onto
`/home/symphony/.codex/auth.json`; `bind.create_host_path: false` makes a missing source file a
deployment error. Compose does not load this non-default override automatically, so every worker
deployment command must name it.

## Agent execution backend

`ExecutionBackend.for_executor/1` binds the selected executor to three typed functions.
For `codex_agent` these are the existing `Codex.AppServer` operations.

- `start_session(workspace, opts)` returns an opaque handle or a startup error. The backend
  owns cleanup on failed startup. A successful session pairs the handle with its callbacks.
- `run_turn(handle, prompt, issue, opts)` sends one turn. The `on_message` callback receives
  session identity, progress, usage notifications and terminal events in order. The result
  carries a session ID and optional handoff on success, `{:blocked, outcome}`, or a typed error.
  A blocked outcome carries the turn reason and request detail. Both runner paths close the
  session before returning the [terminal result](spec-agent-runner.md).
- `stop_session(handle)` ends the runtime process and releases its resources. Worker shutdown
  calls it from the supervising process to interrupt a live turn. The turn owner also calls it
  during cleanup, so the backend must accept closing the interrupted handle again.

`AgentRunner` keeps one session across continuation turns, including the Codex thread ID.
`Worker.Executor` uses `run_once/6` for a single turn in both checked-out and prepared workspaces.
It publishes the session to the cancellation monitor before sending the turn and closes it
in an `after` block. Validation and handoff remain worker responsibilities.
`PRReview.Runner` still calls `Codex.AppServer.run/4` directly. SYM-200 owns that separate path.

## Published deployment shape and acceptance

The release worker stack has one authoritative file set:
`compose.yaml + compose.worker-release.yaml + compose.host-override.yaml`, with the
`execution-worker` profile and services named `symphony` and `execution-worker`. The release shape
removes builds, requires immutable Panel and worker images, selects `SYMPHONY_EXECUTION_MODE=worker`,
and replaces the Panel volume list without `codex_home`. Centralized local Panel paths keep
`codex_home`; the host override is shared by local opt-in workers and the release path and carries
only machine-specific worker binds, currently the host `auth.json` bind. It does not define image,
build, profile, service identity, execution mode, network, pull policy, or release-shape values.

Every Codex-capable image copies `/usr/local/bin/codex` and `/usr/local/bin/codex-code-mode-host` from the shared
standalone-binary stage. That stage pins Codex `0.177.3`, maps `amd64` to `x86_64-unknown-linux-musl` with SHA-256
`bd983f2a0525cef736287e86eccc741b51867252eea891ecc2967ad6c83e191a`, maps `arm64` to
`aarch64-unknown-linux-musl` with SHA-256
`88db59695c8cf9637ae9ac9978e037d969d11c1d862f7e26847af44803746080`, and verifies the selected
official release archive before extraction. The Codex packaging adds no Node.js, npm, npx,
`node_modules`, or JavaScript wrapper. The published worker-mode Panel selects the Codex-free stage.
CI owns runtime smoke for both architectures; implementation validation remains static and never
invokes a container engine.

The bundled `codex-code-mode-host` enables dynamic/code-mode tools, including Linear tools.
It uses `codex-code-mode-host-${codex_target}.tar.gz` from the same
`rust-v${CODEX_VERSION}` release: `x86_64-unknown-linux-musl` uses
`CODEX_CODE_MODE_AMD64_SHA256=f3a06d6cbb093796a7bb05e4fd5bf49830f4f4f7c1ad1370bf3d6a19132512ce`,
and `aarch64-unknown-linux-musl` uses
`CODEX_CODE_MODE_ARM64_SHA256=2e90adae0a2d48c4527bb0d66a6cd7cf7d9597ec6c84141777370033cd014dbe`.
The archive is checksum-verified before extraction and installed with mode 755 at
`/usr/local/bin/codex-code-mode-host`. CI smoke asserts `command -v codex-code-mode-host`
for every Codex-capable image while retaining the Node.js/npm/npx absence checks.

Operators provide one full lowercase commit SHA to `scripts/deploy.sh deploy` or `check`. The
deploy command explicitly pulls the Panel and worker images before the PostgreSQL custom-format
backup, atomically writes `SYMPHONY_IMAGE`, `SYMPHONY_EXECUTION_WORKER_IMAGE`, and
`SYMPHONY_EXECUTION_WORKER_SOURCE_REVISION`, runs migration, and switches both app services in one
Compose call. Later calls use `--no-build` and never pull again. A failing stage stops immediately
and reports the stage, target, three pins, and both actual image references. `check` is read-only.
Success requires `images: same sha`, `migrations: current`, `worker session: online`, and
`pins: current`; the command then only tells the operator to enable listening manually.

This bind shares the host's account-level Codex login rather than a worker-scoped token. The worker
therefore has every permission granted to that login, and compromise of the worker exposes the same
credential boundary as compromise of the host login. Host and worker refreshes can race: one side's
single call may fail after the other rotates the refresh state, then recover on its next call after
reading the updated shared file. The named volume's older `auth.json` is neither migrated nor
deleted; the deeper bind is authoritative while the override is loaded.

A claim enters through the Orchestrator mailbox and is admitted against the current in-memory
listening mode before any Linear candidate read. `not_listening` returns an empty claim immediately;
`listening_refine_only` filters each sorted candidate through the same refinement-state policy used
by centralized dispatch, so an earlier implementation candidate cannot hide a later refinement
candidate; `listening_all` admits both profiles. An admitted claim is then created from a live Linear
candidate read, absence of an uncleared persisted `blocking_decision`, and a second
state/dependency/routing/listening/blocking-decision check. Claim preparation and side-effect commit run in separate supervised tasks under a single
in-flight reservation. Preparation retains its 5000 ms deadline; an uncertain commit retains stable
run/assignment/event identities until confirmed instead of being killed by that deadline. The
6000 ms public call can return `worker_claim_pending` while the commit continues. Repeated claims by
the owning worker/session recover the same published lease. See the owning
[claim design](worker-panel-decoupling-design.md) and
[normative contract](spec-orchestration.md#worker-claim-preparation-and-commit) for timeout, retry,
stop, and stage-observability semantics. The Panel
derives the worker started state from the single `AgentRunner.Policy` profile-to-started-state
contract: refinement claims validate and apply `Todo -> Refining`, while implementation claims
validate and apply `Ready -> In Progress`. The assignment is returned only after that Linear state
update succeeds. The assignment issue, payload issue, and rendered prompt current state use the
started state, so refinement worker completions operate from `Refining -> Needs Refinement Review`
and implementation handoff still operates from `In Progress -> Ready to Merge`. The assignment ID
is carried in the existing `task_id` and `lease_id` JSON fields; it is not a database task. The
claim derives source preparation from the workflow decision passed to
`Orchestrator.Events.worker_assignment_payload/5`. Its assignment wire has one `source` object
containing `repository`, `default_branch`, `implementation_branch`, `source_strategy`, and
`checkout_depth`; the former `repository` object is absent. `limits.initialize_timeout_ms` carries
the same decision's initialization budget. The remaining issue, rendered profile prompt, hooks,
Codex settings, and allowed handoff updates keep their existing sources. The Panel projects the
project's ordered required gates through that same resolved profile: implementation assignments
carry the exact project list, while refinement assignments carry `[]`.

`SymphonyElixir.RunAdmission` resolves that workflow decision once, after candidate revalidation
and worker/session selection and before issue, run, assignment, workspace, or executor writes. The
decision has exactly `execution_mode`, `workspace_authority`, `source`, and `limits`; the worker run,
in-memory assignment, payload, and Orchestrator running entry consume the same value. HTTP-worker
readiness is the selected live worker/session context and never contains or derives a worker-local
path. Repository, default branch, implementation branch, source strategy, and checkout depth come
from the composed project slice. An unavailable worker surface returns `environment_unavailable`
before side effects.

`Worker.ExecutionPayload.from_task_payload/1` reads only that `source` object and emits worker-v1
`repository`, `default_branch`, `branch`, `source_strategy`, `checkout_depth`, and
`initialize_timeout_seconds`. It rounds milliseconds upward exactly once at this boundary.
`Worker.Payload` accepts only non-blank repository/default/task branches, clone strategy, and
positive depth and timeout values; it supplies no worker default or old-wire compatibility path.
The worker has neither a Linear client nor a Linear credential.

For the stall timeout, the resolved combined workflow field is `codex.stall_timeout_ms`. The Panel
copies that value into assignment `limits.stall_timeout_ms`, and
`SymphonyElixir.Worker.ExecutionPayload.from_task_payload/1` maps it to worker-v1
`codex.stall_timeout_ms` for `SymphonyElixir.Worker.Payload.parse/1`. This boundary defines no second
timeout source. [Orchestration §8.5](spec-orchestration.md#85-active-run-reconciliation) owns the stall decision
contract.

Worker admission persists the issue, locks that row, checks for a running issue run, and creates the
new run in one PostgreSQL transaction. A partial unique index on running issue runs is the final
cross-caller boundary. Two independent claim callers that select the same candidate can therefore
publish at most one run and assignment; the loser returns `admission.reason = active_run` with the
winning run id. Local claim gates such as listening, capacity, session freshness, and an existing
assignment do not call Linear. Candidate admission is a separate measured path and performs the
live Linear reads. Claim cadence and `poll_after_seconds` remain unchanged.

History-based duplicate-run gating treats only `Refining` and `In Progress` as worker started
states. A candidate in either state can be claimed only when the latest worker run is terminal
(`succeeded`, `failed`, or `cancelled`); a non-terminal latest worker run prevents duplicate
assignment. A `Todo` candidate with a running run older than the assignment lease window represents
explicit operator rerun intent: the same admission transaction first terminates the orphan with
`assignment_expired` evidence and then creates one replacement run. Repository defaults still leave
`tracker.active_states` at `Todo`, `Ready`, and `In Progress`, so `Refining` is not a default dispatch
state.

Each normal Orchestrator poll performs one installation-level candidate query. The query states are
the union of `tracker.active_states` from every enabled workflow. `dispatch_scope` selects one of
three exact filter shapes: state only; team key plus state; or team key, Linear project slug, and
state. Omitting the optional project predicate admits both project-associated and `project = null`
issues. A project predicate without a team is rejected as `linear_project_requires_team` before
GraphQL construction or transport. The offline query contract pins the external `team.key.eq`
relation-filter assumption.

Candidate scope and execution context are separate decisions. A candidate with a Linear project is
resolved to the single enabled workflow whose composed `tracker.project_slug` matches
`issue.project.slugId`. A candidate without a Linear project resolves only through the explicit
internal `dispatch_scope.fallback_project_slug`. Missing or ambiguous context remains visible as a
typed `admission_rejected` result and creates no run. After resolution, admission checks the issue
state against that workflow's own `tracker.active_states`; the query union can widen reads but cannot
widen dispatch. The existing poll-in-progress gate prevents overlapping rounds. A failed query ends
the round and waits for the next fixed `polling.interval_ms` tick.

One supervised process group owns checkout, hooks, Codex, validation, and handoff for an assignment.
It renews only that assignment and emits accepted/progress/completed/failed/cancelled events with
project, issue, run, worker/session, and assignment correlation. The Panel rejects expired or
mismatched events. Restricted Linear tool audits use the same worker task-event endpoint: the
worker sends a non-terminal `linear.tool_call` event with assignment correlation, and only the
Panel persists it. The forwarded audit surface includes every `linear_task_read`,
`linear_task_update`, `linear_issue_create`, `create_pull_request`, and `handoff` call, with one
event for each success or failure. PR success evidence is bounded to URL and repository/base/head
metadata; accepted handoff results are bounded, and credentials, tokens, and completion proofs are
redacted before persistence. App-server `params.callId` is forwarded as `tool_call_id` at the
event top level and in its correlation map, alongside applicable issue, run, and session identity.
Failure payloads retain typed code/retryable fields without message matching. Audit delivery
failures are logged as degraded execution and do not change the tool
response or assignment lifecycle. Centralized execution records the same audit locally in the
Panel. For one Codex session, the worker also retains only the successful `create_pull_request` and
state-name-normalized `linear_task_update(target_state: "Ready to Merge")` audit fields needed to
classify a missing final handoff. The successful PR event must provide its URL; branch and commit are
included when present. When both calls succeeded but no `handoff` was submitted, the executor
reports `blocked` / `handoff_failed` with that bounded PR and Linear target-state evidence. Without
that pair or the host-push predicate below, a missing `handoff` remains
`{:handoff_failed, :missing_handoff}` and its bounded detail names the missing event or PR URL.

Centralized and worker execution launch Codex through the same `Codex.AppServer`. Its `initialize`
and `thread/start` handshake responses each have a fixed 30-second startup budget owned by that
module. Later synchronous responses, including `turn/start`, use `codex.read_timeout_ms`, whose
default remains 5 seconds. A startup failure remains one `{:codex_startup_failed, details}` fact;
`details.stage` identifies `initialize` or `thread_start`, and `details.timeout_ms` records the
30,000 ms budget for run-failure evidence. Its bounded Orchestrator summary writes the
`codex_startup_failed` type, stage, and timeout before compressed raw startup output, so long output
cannot displace the structured evidence.

The shared correlation field registry and error-envelope requirements are owned by
[Observability and Tool Error Design](observability-errors-design.md); this design owns their worker
transport behavior.

For a refinement assignment, the worker retains the same-session audit only to prove a successful,
state-name-normalized `linear_task_update(target_state: "Needs Refinement Review")`. A completed
Codex turn without that evidence is not a successful refinement run. The executor emits
`blocked` / `handoff_failed` with bounded `missing_refinement_completion` evidence and uses the
existing structured blocker path, which moves the issue from `Refining` to `Blocked`. A successful
review-state update keeps the ordinary completion path. This refinement condition does not change
implementation `completed_delivery_evidence/1`, PR proof, handoff capture, gate ordering, or the
`Ready to Merge` writeback.

At terminal ingestion, `AssignmentManager` reads `workflow_profile` only from the active assignment
payload and passes it to `RunFailure`; the worker summary does not declare or override the profile.
A refinement `task.failed` whose classification is solely `validation_failed` completes the run
without failure fields. This covers legacy or already in-flight refinement assignments that still
report failed or timed-out gates. More specific source, Codex, handoff, lease, cancellation, and
runtime classifications retain their existing priority. In particular, a missing successful
refinement review-state update remains `handoff_failed / missing_refinement_completion` even when
the same terminal summary contains failed gate evidence. Implementation validation failure remains
`validation_failed`.

Source preparation uses the assignment's single initialization budget for clone, fetch, remote
branch lookup, targeted deepen, merge-base, merge, checkout, and DAG verification. It captures the
configured default ref once as `base_sha`; a missing task branch starts there, while an existing
branch retains its pre-sync `task_sha`. If shallow tips hide their common ancestor, the worker
deepens only the explicit default/task refspecs by `checkout_depth`, stopping as soon as merge-base
is visible. After every successful deepen it checks the captured `base_sha` and `task_sha` merge
base before making another deepen decision; global visible-commit count is not a progress or
success gate because shallow-boundary changes make that count non-monotonic. It merges the immutable
`base_sha` and verifies both captured SHAs as HEAD ancestors plus exact remote-default merge-base
before hooks or Codex.

The offline Git regression uses unequal linear branches: the task side exposes the shared root
before the default side reaches it. The final deepen connects already visible commits, leaves the
global count unchanged, and must still succeed. This fixture works with Git 2.50.1 and 2.55.0;
it does not depend on the merged-branch shallow-boundary bug fixed in Git 2.54. The original
`after_count <= before_count` assertion remains, and restoring the count-based gate makes this
regression fail with `merge_base_no_progress`.

A command timeout becomes executor reason
`source_preparation_timeout`; the terminal `task.failed` summary carries phase-specific command
evidence, the source operation, actual duration, and bounded recent output. A command that times
out before producing output uses the stable operation-specific text `<operation> timed out without
command output`, while the reason, phase, operation, and any available output remain unchanged.
`WorkerResult.limits/0` is the single worker and Panel source for the 4096-byte source/output
producer budget. `Worker.Command` and
`Worker.Validation.write!/2` reserve the truncation marker inside that budget, so the final UTF-8
value including the marker never exceeds 4096 bytes. This worker summary contract does not create a
second timeout source or change the independent run-failure persistence vocabulary.

Terminal event delivery retains one event ID while the Panel reports a retryable failure and the
configured lifecycle attempt limit has not been reached. A non-retryable
`invalid_worker_summary` 422 stops after that rejection; any retryable failure stops at the attempt
limit. In both cases the worker removes the assignment from its active lease heartbeat. The Panel
has already retained the rejected summary evidence for `invalid_worker_summary`, so assignment
expiry persists that evidence in an `assignment_expired` terminal failure. An exhausted transport
failure uses the ordinary assignment-expiry terminal. Neither path leaves the run in `running`.

Every command launched through `Worker.Command` applies the canonical `RuntimeProxy` port
environment. This covers source preparation, project setup, required gates, and handoff. Each
supported upper- or lower-case proxy variable is passed with its trimmed non-blank value; a missing
or whitespace-only value is explicitly removed from the child environment, while non-blank
`NO_PROXY` values remain intact. Compose leaves optional worker `HTTP_PROXY` and `HTTPS_PROXY`
values empty when their deployment settings are absent. Without removal, a child inherited those
empty entries, and the locked `elixir_make 0.9.0` downloader parsed the empty proxy to a URI with a
nil host before calling `String.to_charlist/1`. The downloader runs only on a precompiled artifact
cache miss, which made the dependency-build failure depend on cache contents. Normalizing at the
command boundary makes both cache states use the same proxy contract.

A non-timeout preparation error is normalized at the executor boundary to
`reason: source_preparation_failed`, top-level `phase: source_preparation`, and bounded evidence
using only `clone_failed`, `fetch_failed`, or `checkout_failed`. Fetch/deepen use `fetch_failed`;
branch lookup, merge-base exhaustion, merge, checkout, and DAG verification use `checkout_failed`.
The terminal validator accepts this exact shape, and persistence maps it to the existing
`source_preparation_timeout` classification.

When the captured SHAs still have no merge base after the repository becomes non-shallow, source
preparation instead emits `outcome: blocked` and `reason: source_topology_invalid`. Its
`checkout_failed` evidence uses operation `merge_base_exhausted` and records the default/task refs,
captured SHAs, configured checkout depth, and `repository_shallow: false`. The Panel maps that
terminal reason to the existing persisted `source_preparation_timeout` classification, immediately
persists a blocking decision, and does not increment the issue failure count or schedule a retry.
No new persisted classification or database migration is introduced.

For implementation assignments, an accepted `handoff` dynamic-tool call only captures the final
comment/result/references in the Codex turn and reports `linear_updated: false`. Except for the two
structured blocker predicates, the executor requires that payload before invoking
`Validation.run/3`; once every required gate passes, it adds the fixed `Ready to Merge` target and
performs the restricted Linear writeback. No Codex-side `linear_task_update` completion request is
part of this worker path.

The same assignment lifecycle feeds the Panel's live orchestrator snapshot. A successful claim that
creates the worker run, applies the profile-derived started state, and returns the assignment enters
`running`. Progress events can carry `codex_session_started` or a Codex app-server message under the
task progress payload; the Panel uses those messages to update session identity, last event/message,
rate limits, and absolute token totals with the same delta accounting as centralized execution.
Terminal events, cancellation, expiry, and stale-run reconciliation leave `running`; successful or
cancelled endings clear the current entry, failed endings either enter orchestrator retry state or,
when exhausted, persistent blocking, and blocked endings create the same persistent blocker path as
centralized blocked outcomes. An implementation with no handoff is classified as host-push only
when the payload issue description's first line that is non-empty after trimming, itself trimmed of
surrounding whitespace, is exactly `交付路径:宿主 push` and the workspace root contains
`<issue-identifier>.patch`. After required gates run, the worker emits
`blocked` / `handoff_failed` with only that root-relative path and `需宿主 push`; self-reported
blocked payloads, marker-only, patch-only, and permission-detail-only signals do not qualify.

If the Codex command-execution capability is unavailable inside the worker, including the known
bwrap/user-namespace failure mode, the worker reports a terminal failed outcome with a distinct
reason instead of leaving the assignment `In Progress` until a stall or turn timeout.

A `turn/completed` frame whose normalized `params.turn.status` is `failed` is a terminal Codex
failure, never a successful completion candidate. The AppServer retains only bounded
`codex_error_info` and `will_retry` fields from the same turn's `error` notification. An observed
`codexErrorInfo=serverOverloaded` becomes `codex_upstream_capacity`; every other failed completion
becomes `codex_turn_failed`. The executor's existing failed return ends the pipeline before
validation and handoff, so the worker emits only `task.failed`, reports `validation_status=pending`,
and marks every declared gate `not_run`. The stable reason is copied into the terminal event and
`runs.failure_reason`; the raw executor detail is not copied into the terminal JSON or run failure
evidence. `will_retry=false` describes Codex AppServer behavior only. Symphony still counts
that failed run as one attempt in the existing failure budget, schedules the existing retry while
budget remains, and creates the existing persistent blocker after exhaustion.

Terminal summaries report validation evidence from the executor result rather than inferring it
from the terminal event type. When validation ran, `validation_status` reflects its overall result
and `gates` contains the ordered gate results that actually ran. When execution ends before
validation, `validation_status` is `pending` and every required gate from the assignment is emitted
as `not_run`; the list is empty only when the assignment declared no required gates. In particular,
a missing implementation handoff fails before validation with reason `handoff_failed`, preserves
`missing_handoff` in deterministic JSON detail, and marks the assignment's required gates
`not_run`; its bounded detail also names the missing completed-delivery event or PR URL. The two
structured missing-final-handoff blockers run validation first, remain `blocked` when a gate fails,
and preserve the actual result in the terminal summary. Failure detail is serialized from structured
executor terms and never uses Elixir `inspect/1` syntax.

The accepted terminal task event and `runs.execution_summary` retain the original legal
`validation_status` and ordered `gates` even when the active refinement profile prevents that
validation evidence from becoming a run failure. New refinement assignments normally report
`passed` with `[]`; implementation evidence and failure semantics are unchanged.

The worker normalizes every non-passing gate detail once while building the terminal summary. It
first replaces each Unix or Windows absolute path recognized by the Panel's existing
`WorkerResult` path grammar with `[worker-local path]`. It then retains a diagnostic head and tail
around `... (truncated) ...`, counting the marker within the independent 2048-character
`max_detail` budget. Gate name, status, exit code, and command text already present at the retained
edges remain available. Path replacement precedes truncation so a cut path cannot evade the Panel
validator. The terminal top-level JSON detail contains status and reason only; it does not duplicate
the executor's unnormalized `result.detail`. The same normalized gate value therefore reaches the
accepted task event, run execution summary, run failure evidence, and terminal run event.

The Panel continues to reject a directly submitted path-bearing, secret-bearing, or oversized gate
detail. Worker normalization does not clean secret-bearing gate text, so that text still reaches the
existing validator and prevents persistence. The character-counted gate budget and byte-counted
source/output budget are separate contracts published together by `WorkerResult.limits/0`.

`agent.max_retry_backoff_ms` caps only orchestrator failure-retry scheduling. A worker claim request
contains no issue identifier for a prospective assignment and the worker keeps no per-issue retry or
cooldown state. Worker re-claim cadence follows the Panel's `poll_after_seconds` response and the
next claim is governed by Panel admission, including any persisted `blocking_decision`.

When a worker attempt enters active retry, Orchestrator refreshes worker capacity through the same
execution-mode projection, removes that retry's claim ownership, and preserves `failure_counts`.
It does not route the retry through a Panel-local or centralized-SSH agent. A later fresh live claim
must revalidate Linear and resolve a new worker admission, run, and assignment while continuing the
same failure budget.

Listening off stops all future dispatch, including worker HTTP claims, before candidate reads, run
creation, issue transition, or `task.accepted` persistence. Start-listening, stop-listening, and the
full worker claim admission/creation transaction share the Orchestrator mailbox boundary. Therefore
a successful stop response waits for any earlier claim to finish, and every claim admitted afterward
sees `not_listening`. An ordinary stop does not alter an existing assignment or running Codex turn.
Force-stop and cancel-current are explicit cancellation controls. Force-stop turns listening
off, keeps the existing centralized rollback/force-stop behavior, and cancels the current worker
assignment through the same assignment-scoped path used by cancel-current. Cancel-current targets
only the current in-memory worker assignment and does not change listening mode; when `project_id`
is supplied, it matches only that project and reports no active assignment on mismatch.

Worker cancellation is a synchronous control result backed by an in-band worker handshake. The
Panel records a pending cancellation on the current assignment and returns a `cancel_task` command
only to the owning worker/session heartbeat that still reports the matching active lease. That lease
is not renewed after the cancel command is delivered. The worker logs the command, emits
`task.progress` with phase `cancelling`, stops the executor, closes the active Codex app-server
session, terminates the recorded app-server process, and then reports terminal `task.cancelled`.
The Panel accepts the result as `cancelled` only after that terminal event is persisted, the run is
transitioned to `cancelled`, and the orchestrator has been notified of `:cancelled`.

The shared cancellation result has three meanings. `cancelled` means one matching assignment was
terminally cancelled and the worker-side Codex execution for that assignment has stopped.
`no_active_assignment` means no current in-memory assignment matched the request, so no worker stop
was requested and the response says nothing about stale worker-local processes. `failed` means the
required server-side event/run transition, worker cancel delivery, or worker-side termination did
not complete or could not be verified within the cancellation window. Force-stop returns this typed
shape in `cancelled_tasks` while preserving its existing top-level keys.

Heartbeat is a success/renewal signal, not queued work and not a synchronous worker/session
database-write gate. After controller identity/protocol parsing, the Panel records worker/session
freshness through a coalesced asynchronous history observer whose result is ignored by the worker-v1
protocol. Heartbeats that report no active lease return success with an empty renewal list without
entering the assignment manager queue. Heartbeats that report an active lease can renew only the
current matching in-memory assignment. Claim and reconciliation tracker I/O runs outside the
assignment manager process, so this renewal section contains only in-memory lease/cancellation
transitions. If that bounded renewal section cannot complete in time, the
Panel returns HTTP 503 with `worker_heartbeat_unavailable`, `retry_after_seconds`, and
`Retry-After`; worker/session history-write delay or failure cannot produce that response and does
not create a task, assignment, run failure, metric increment, or repair action.

Event and expiry database writes also run in supervised tasks, independently of lease renewal.
Their ordering, commit acknowledgement, retry identity, and expiry race rules are owned by
[Worker Event Persistence and Lease Isolation](spec-orchestration.md#worker-event-persistence-and-lease-isolation).

A terminal failure, worker loss, or expiry ends the run and assignment. There is no task requeue. A
later run can start only after a new live Linear claim proves the issue eligible. Every persistent
blocker producer uses `BlockingDecision.new/6` with the live Linear state and owning non-empty run
id: failure and no-progress use the current running entry, merge conflict uses the second
`Ready to Merge` read plus completed handoff run, and review findings use the review run plus their
delivery-time `Ready to Merge` read. Persisted issue state is never a producer scope source.

The execution worker keeps a completed assignment and its terminal payload until the Panel accepts
that exact terminal event. A Panel 503 uses the existing fixed lifecycle retry interval. Passing the
former bounded-attempt threshold no longer drops the pending terminal or frees the assignment; the
worker continues delivery with the same task and lease identity. After the Panel recovers, one
accepted failure terminal closes the original run through `RunLifecycle`, including non-empty
`finished_at`, `failure_reason`, and `failure_evidence` derived from the original summary. This
delivery retry does not change claim cadence and does not add exponential backoff or a cooldown.

Candidate selection and tracker revalidation share one validity rule. A completed transition
expects live `Blocked`; every other decision expects `origin_state`. That state and the decision
`run_id` must match the latest persisted issue run. Missing scope is typed `missing_scope`; a state
mismatch or newer run also makes the decision stale. The same claim compares the observed JSON and
atomically clears `blocking_decision` / `no_progress_streak` to `NULL` / `0`, releases only the old
run's blocked, retry, failure, and stale-claimed projection, records the scoped clear event, and
continues later gates. A replacement race is re-read without clearing its streak or projections,
and a same-claim newer running projection remains intact. A manually newer run is explicit retry
intent. Persisting a terminal blocker cancels pending automatic retry so a valid blocker cannot
immediately invalidate itself. Valid blocker claims retain `reason: blocking_decision`; their skip
logs include issue, reason, origin state, run id, and decision time. The one-time migration enriches
only non-null decision JSON that lacks `origin_state`, using `issues.state`; an already scoped
decision is unchanged, including on a repeated migrator invocation. Neither existing database
column is removed. The database-free worker suite covers equivalent post-cutover fixtures, while
the opt-in PostgreSQL smoke is the host-run proof for the migration and column assertions.

Listening rejection evidence is `{reason: not_listening, capacity: 0, listening_mode:
not_listening}`. A refine-only batch containing no refinement candidate uses `reason:
listening_mode` with the current mode. Both paths log `event=worker_claim_skip` with worker/session,
reason, mode, and capacity. These response and log fields use the same Orchestrator mode exposed by
the control and state APIs; no listening value is persisted in the assignment manager or workflow.

Panel restart deliberately loses the assignment and payload. Each reconciliation round deduplicates
enabled workflows by `tracker.project_slug`, then a single supervised task performs one Linear `In
Progress` fetch per distinct slug. The whole task has a 5000 ms budget; timeout terminates the round,
no later round overlaps it, and the manager accepts only the current round-reference result cast.
Linear 400, 429, 5xx, and typed transport failures persist a project-associated
`linear.request_failed` event and end that round. Reconciliation combines those Linear results with
latest persisted run/event time. Reconciliation consumes the shared `linear.request_failed` base
payload contract owned by [Panel / Worker 执行设计](worker-panel-decoupling-design.md); event formatting
must preserve the AssignmentManager process and its current assignment so a later reconciliation
round can run. When a run remains running beyond the lease window but no current assignment exists,
it records one `run.orphaned` operator signal. It does not move the Linear issue, terminate the run,
or dispatch a replacement. Worker heartbeat absence is supporting evidence only. Late events remain
fenced by assignment identity.
PostgreSQL stores worker/session identity and run/event history, never queued work or active leases.

Centralized mode remains the default. Worker mode is opt-in. Multi-worker scheduling, distributed
claim, and a separate verifier are outside this contract. Implementation validation may statically
inspect deployment configuration but does not run container engines or image-level checks.
