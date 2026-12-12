---
title: Issue Tracker Integration Specification
genre: spec
domain: [spec, linear-integration]
status: current
language: en
owner: SymphonyElixir.Linear.Client
updated: 2026-10-07
---

# Issue Tracker Integration Specification

## 11. Issue Tracker Integration Contract (Linear-Compatible)

### 11.1 REQUIRED Operations

An implementation MUST support these tracker adapter operations:

1. `fetch_candidate_issues()`
   - Return issues in the installation dispatch scope and the union of enabled-project active states.

2. `fetch_issues_by_states(state_names)`
   - Used for startup terminal cleanup.

3. `fetch_issue_states_by_ids(issue_ids)`
   - Used for active-run reconciliation.

### 11.2 Query Semantics (Linear)

Linear-specific requirements for `tracker.kind == "linear"`:

- `tracker.kind == "linear"`
- GraphQL endpoint (default `https://api.linear.app/graphql`)
- Auth token sent in `Authorization` header
- Each enabled Symphony Project's required `tracker.project_slug` maps execution context to Linear
  `project.slugId`; it does not define the installation candidate filter.
- Candidate query states are the exact union of enabled workflows' `tracker.active_states`.
- Candidate filters MUST use exactly one of these shapes:

| `dispatch_scope` | Required filter |
| --- | --- |
| team `KRN`, project null | `team.key.eq = KRN` plus state; omit the project predicate |
| team `KRN`, project `koroni` | `team.key.eq = KRN`, `project.slugId.eq = koroni`, plus state |
| team null, project null | state only; omit team and project predicates |

- The query MUST select `team { key }` and nullable `project { slugId }`. The exact external
  `team.key.eq` relation-filter shape is an offline boundary-contract assumption.
- After query normalization, a project-associated candidate resolves to the unique enabled
  Symphony Project with matching `tracker.project_slug`. A null-project candidate resolves only to
  the enabled internal project named by `dispatch_scope.fallback_project_slug`.
- Admission MUST check the resolved workflow's own `tracker.active_states`; union membership alone
  never authorizes dispatch.
- Issue-state refresh query uses GraphQL issue IDs with variable type `[ID!]`
- Pagination REQUIRED for candidate issues
- Page size default: `50`
- Network timeout: `30000 ms`

Important:

- Linear GraphQL schema details can drift. Keep query construction isolated and test the exact query
  fields/types REQUIRED by this specification.

A non-Linear implementation MAY change transport details, but the normalized outputs MUST match the
domain model in [spec-domain-model §4](spec-domain-model.md).

### 11.3 Normalization Rules

Candidate issue normalization SHOULD produce fields listed in [spec-domain-model §4.1](spec-domain-model.md).

Additional normalization details:

- `labels` -> lowercase strings
- `blocked_by` -> derived from inverse relations where relation type is `blocks`
- `priority` -> integer only (non-integers become null)
- `created_at` and `updated_at` -> parse ISO-8601 timestamps
- `team_key` -> `team.key`
- `project_slug` -> `project.slugId`, preserving null

### 11.4 Error Handling Contract

RECOMMENDED error categories:

- `unsupported_tracker_kind`
- `missing_tracker_api_key`
- `missing_tracker_project_slug`
- `linear_api_request` (transport failures)
- `linear_api_status` (non-200 HTTP)
- `linear_graphql_errors`
- `linear_unknown_payload`
- `linear_missing_end_cursor` (pagination integrity error)
- typed context rejection such as `missing_fallback_project`, `missing_linear_project_context`,
  `issue_team_out_of_scope`, or `issue_project_out_of_scope`

Orchestrator behavior on tracker errors:

- Candidate fetch failure: log and skip dispatch for this tick.
- A successful empty fetch emits `fetch_empty`; a context/admission failure emits
  `admission_rejected` and creates no run.
- Running-state refresh failure: log and keep active workers running.
- Startup terminal cleanup failure: log warning and continue startup.

### 11.5 Tracker Writes and Implementation Handoff

- Codex requests ordinary task-scoped mutations through the restricted `linear_task_update` tool;
  raw Linear GraphQL is not exposed to the agent.
- Worker implementation completion uses the `handoff` dynamic tool after `create_pull_request`.
  Its final comment, structured result, and references MUST contain the same-session PR URL/proof;
  acceptance captures the payload without updating Linear.
- `Worker.Executor` MUST require captured handoff before required gates, then write the payload and
  fixed `Ready to Merge` target through the restricted Linear backend only after every gate passes.
  The Linear state update is last. Codex MUST NOT use `linear_task_update` as the worker completion
  action.
- PR failure leaves the issue in `In Progress`. Linear write failure after PR creation is typed and
  visible so a retry can reuse the already-open PR.
- `Ready to Merge` is a waiting state for ordinary issue dispatch. Symphony may deliver one
  post-handoff review conclusion for the exact immutable PR head, but performs no
  `Ready to Merge -> Done` write; Linear's
  GitHub merged-PR automation owns successful completion.
- Approve delivery adds one concise Linear comment containing the reviewed head and leaves the
  issue in `Ready to Merge`. Findings first persist a typed review blocking decision, then
  idempotently comment and request `Ready to Merge -> Blocked`. Existing blocker evidence is never
  overwritten; the review job records the delivery conflict for operator resolution.
- The control plane may return a confirmed conflicting PR to `Ready` under
  [orchestration §8.2.1](spec-orchestration.md#821-ready-to-merge-merge-conflict-reconciliation).
  The implementation agent has no new Linear transition authority.
- Human change requests move `Ready to Merge -> In Progress`; Codex updates the same branch/PR and
  submits `handoff` again after validation and `create_pull_request` reuse.
- Human recovery may move a review-blocked issue `Blocked -> In Progress` so the same PR receives a
  new review only after a new backend-resolved head OID is handed off.
