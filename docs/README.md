---
title: Documentation Index
genre: meta
domain: [governance, docs]
status: current
language: en
updated: 2026-10-08
---

# Documentation Index

This index classifies every Markdown document directly under `docs/` by the L0-L5 layer model
(see [AGENTS.md](../AGENTS.md) and [documentation-system-design.md](documentation-system-design.md)).
Each document belongs to exactly one layer; each contract has exactly one owning document and
other documents link instead of restating.

## L0 — Governance

| Document | Purpose |
| --- | --- |
| [README.md](README.md) | This index and layer registry. |
| [decisions.md](decisions.md) | Accepted architectural and process decisions (ADR log). |
| [documentation-system-design.md](documentation-system-design.md) | Documentation governance and migration design. |
| [documentation-alignment.md](documentation-alignment.md) | Claim-level consistency matrix (canonical topic -> owning document). |

## L1 — System Architecture

| Document | Purpose |
| --- | --- |
| [ARCHITECTURE.md](ARCHITECTURE.md) | Process topology, trust/data boundaries, cross-cutting invariants, direction. |
| [long_term_direction.zh-CN.md](long_term_direction.zh-CN.md) | System direction and technology roadmap. |

## L2 — Backend Design

| Document | Purpose |
| --- | --- |
| [design.md](design.md) | Repository layout, package conventions, module map, **Feature Design Index**. |

## L3 — Feature Designs

| Document | Purpose | Status |
| --- | --- | --- |
| [worker-panel-decoupling-design.md](worker-panel-decoupling-design.md) | Panel / worker execution boundary. | landed |
| [execution-runtime-design.md](execution-runtime-design.md) | Single trusted external worker runtime, in-lease validation, and handoff. | landed |
| [antigravity-cli-integration-design.md](antigravity-cli-integration-design.md) | Optional Antigravity CLI backend feasibility and single-issue experiment | proposed |
| [host-side-probe-design.md](host-side-probe-design.md) | Proposed host-side execution probe, deterministic routing, identity, and implementation roadmap. | proposed |
| [workspace-source-layout-design.md](workspace-source-layout-design.md) | Workspace source layout. | landed |
| [codex-linear-interaction-design.md](codex-linear-interaction-design.md) | Codex/Linear interaction behavior. | landed |
| [codex-linear-implementation-workflow-design.md](codex-linear-implementation-workflow-design.md) | Codex/Linear implementation workflow. | landed |
| [pr-review-design.md](pr-review-design.md) | Durable, immutable post-handoff pull request review. | landed |
| [codex-linear-task-refinement-workflow-design.md](codex-linear-task-refinement-workflow-design.md) | Codex/Linear task refinement workflow. | landed |
| [dashboard-color-system-design.md](dashboard-color-system-design.md) | Dashboard color system. | landed |
| [hot-update-design.md](hot-update-design.md) | Hot-update capability. | landed |
| [operator-profiles-standardization-design.md](operator-profiles-standardization-design.md) | Read-only operator profiles (nap / day_dreaming) single-source contract. | landed |
| [remove-default-project-dependency-design.md](remove-default-project-dependency-design.md) | Multi-project first: default project becomes optional, no auto-create. | landed |
| [default-project-bootstrap-and-remove-design.md](default-project-bootstrap-and-remove-design.md) | Default = empty-DB bootstrap anchor; manual project removal button. | landed |
| [workflow-config-authority-design.md](workflow-config-authority-design.md) | PostgreSQL current workflow is the sole configuration authority; the repository package is example/import material. | landed |
| [agent-facing-dependency-boundary-design.md](agent-facing-dependency-boundary-design.md) | Agent-facing dependency classification, boundary audit, and repeatable checks. | landed |
| [agent-facing-code-design.md](agent-facing-code-design.md) | G-group governance, closed source scope, calibrated thresholds, waterline, checker, and gate integration. | landed |
| [code-locality-design.md](code-locality-design.md) | Repository-wide code locality ownership and enforcement architecture. | landed |
| [repository-verification-design.md](repository-verification-design.md) | Repository setup, gate artifacts, offline tests and V-group audit. | landed |
| [run-failure-classification-design.md](run-failure-classification-design.md) | Closed persisted run failure classification, structured evidence, terminal write boundary, and historical normalization. | landed |
| [issue-persistence-design.md](issue-persistence-design.md) | Persisted issue identity, poll snapshots, worker-owned state, and history projection. | landed |
| [observability-errors-design.md](observability-errors-design.md) | Structured logs, request/tool error envelopes, correlation, operator commands, and source ratchet. | landed |

## L4 — Normative Contracts

| Document | Purpose |
| --- | --- |
| [spec.md](spec.md) | Service specification overview + domain navigation. |
| [spec-domain-model.md](spec-domain-model.md) | Entities, stable identifiers, reference algorithms (§4, §16). |
| [spec-workflow-config.md](spec-workflow-config.md) | Persisted runtime contract, package format, configuration (§5-6). |
| [spec-orchestration.md](spec-orchestration.md) | Issue state machine, polling, workspace management (§7-9). |
| [spec-agent-runner.md](spec-agent-runner.md) | Coding-agent launch/streaming contract, prompts, SSH extension (§10, §12, App A). |
| [spec-linear-integration.md](spec-linear-integration.md) | Linear-compatible operations and error contract (§11). |
| [spec-observability.md](spec-observability.md) | Logging, metrics, token accounting, HTTP surface (§13). |
| [spec-reliability-security.md](spec-reliability-security.md) | Failure model, recovery, security invariants (§14-15). |
| [spec-conformance.md](spec-conformance.md) | Conformance profiles and implementation checklist (§17-18). |
| [logging.md](logging.md) | Logging contract. |
| [token_accounting.md](token_accounting.md) | Token-accounting reference. |
| [persistence_and_auth.md](persistence_and_auth.md) | Persistence and authentication reference. |
| [pull-request-body.md](pull-request-body.md) | Pull request body headings, content shape, and Linear closing-reference contract. |
| [test_database_isolation.md](test_database_isolation.md) | Test database-isolation contract. |
| [negative-assertion-audit.md](negative-assertion-audit.md) | Reproducible negative-assertion inventory and disposition record. |
| [spec-agent-facing-code.md](spec-agent-facing-code.md) | Agent-facing code definitions, threshold semantics, evidence classes, conformance levels, declaration, and sources. |
| [agent-facing-code-audit.md](agent-facing-code-audit.md) | Exact 35-unit constitution audit with reproducible repository evidence. |
| [agent-facing-code-change-discipline-audit.md](agent-facing-code-change-discipline-audit.md) | C-01 through C-06 change-discipline audit with reproducible evidence. |
| [agent-facing-code-n-conformance.md](agent-facing-code-n-conformance.md) | Current N-01 through N-09 navigation facts, glossary, deterministic rules, and ratchet waterline. |
| [agent-facing-code-x-conformance.md](agent-facing-code-x-conformance.md) | Current X-01 through X-05 test-governance facts, checker calibration, and hard-gate waterline. |
| [agent-facing-code-o-conformance.md](agent-facing-code-o-conformance.md) | Current O-01 through O-08 observability/error evidence and ratchet waterline. |
| [code-locality.md](code-locality.md) | Code locality thresholds, scan/exclusion contract, dateless clause baseline, waterline, and L-01–L-08 audit. |

## L5 — Operational Guides

| Document | Purpose |
| --- | --- |
| [analytics.md](analytics.md) | Historical analytics definitions, evidence coverage, and warning thresholds. |
| [user-guide.zh-CN.md](user-guide.zh-CN.md) | Operator guide (zh-CN). |
| [compose.md](compose.md) | Compose, PostgreSQL operations, backup/restore, and SQLite cutover guide. |
| [deployment.md](deployment.md) | Reverse-proxy and Kubernetes deployment guide. |
| [execution-worker-operations.md](execution-worker-operations.md) | Trusted HTTP execution worker deployment, verification, failure drills, and rollback guide. |

## Adding or Changing Documents

- New documents: place in exactly one layer, follow naming conventions (see
  [documentation-system-design.md](documentation-system-design.md) §4), add frontmatter, and
  register here. `mise exec -- mix docs.check` enforces structure, genre/status legality, index
  registration, and owner anchors.
- Drift signals: `mise exec -- mix docs.drift` checks current L1/L4/L5 documents plus
  `documentation-alignment.md` for still-existing module, path, and config identifier references
  and reports owner Git-history freshness (`--freshness-days N`, `--format json`; see
  [documentation-system-design.md](documentation-system-design.md) §9).
  Exemptions live in `docs/drift-allowlist.yml` with a reviewed `reason`; freshness drift is
  **warning-only / non-blocking** (`stale` never fails the command), while invalid references
  and malformed allowlists cause a non-zero exit.
- Feature designs: one concern per `*-design.md` (L3); land status in `design_status`.
- Claim changes: update the owning document (see [documentation-alignment.md](documentation-alignment.md)),
  then fix stale links elsewhere — never copy the claim into a second document.
