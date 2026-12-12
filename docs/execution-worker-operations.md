---
title: Trusted HTTP Execution Worker Operations
genre: guide
domain: [worker, deployment, operations]
status: current
language: en
updated: 2026-11-09
owner: compose.yaml
---

# Trusted HTTP Execution Worker Operations

> Linear is the dispatch source and the Panel keeps one active assignment in memory. PostgreSQL
> runs/events are history, not a recoverable queue. On worker loss, verify no duplicate claim before
> timeout; after timeout reconciliation records an orphan signal but does not move the issue or
> replace the run.
> Any later claim must have a new run and assignment ID, and late old-assignment events are rejected.

This L5 guide operates the opt-in Compose service named `execution-worker`. It is the trusted
worker-v1 HTTP runtime, not the Dockerfile `worker` target used for centralized SSH execution.
`centralized` remains the default. Enabling the profile alone does not route work; routing changes
only when `SYMPHONY_EXECUTION_MODE=worker` is applied to a newly started Panel.
For each claim, the worker launches `codex app-server`, drives one JSON-RPC turn over stdio, and
stops the session before running required gates and handoff commands.

Execution ownership is deliberately exclusive. The default centralized Panel combines control
with local execution, so its image contains Codex and its service mounts `codex_home`. The
published worker-mode Panel is pure control: it is built with `SYMPHONY_EMBED_CODEX=false`, has no
Codex binary or `CODEX_HOME`, and does not mount Codex credentials. The `execution-worker` image
contains the checksum-verified standalone Codex binary and `codex-code-mode-host`, with no
Codex-provided Node.js, npm, or npx runtime. Its `execution_worker_codex` volume stores configuration, logs, and
session data, while `compose.host-override.yaml` binds the host's live `auth.json` over the deeper
`/home/symphony/.codex/auth.json` path.

The Panel's instance workflow owns its local `workspace.root`; in Compose, Runtime / Agents Save
and confirmed Settings / Import validate `/data/workspaces` against the Panel filesystem. The execution worker independently owns
the `/worker/workspaces` lease root used for checked-out assignments. The Panel root gate does not
probe or validate that worker lease volume. This boundary is owned by
[Workspace Source Layout 设计](workspace-source-layout-design.md#workspace-root-有效性门禁).
The immutable admission and worker/session authority boundary is owned by
[External execution runtime](execution-runtime-design.md) and
[Panel / Worker 执行设计](worker-panel-decoupling-design.md); this operations guide does not define a
second readiness or cleanup rule.

## Host-probe process

The host probe is a separate operator-started host process and is not a Compose service. Start the
same release with `SYMPHONY_ROLE=host_probe` and provide `HOST_PROBE_TOKEN_FILE`,
`HOST_PROBE_WORKSPACE_ROOT`, and `HOST_PROBE_CODEX_LAUNCHER`. Optional
`HOST_PROBE_CAPABILITIES` is a comma-separated subset of the Panel allowlist, and
`HOST_PROBE_SOURCE_REVISION` is registration evidence. The process always connects to
`http://127.0.0.1:4001`; there is no configurable LAN or public endpoint.

The operator owns the host account, token path and permissions, process environment, launcher,
workspace contents, credentials, and isolation. The probe reads the token contents without a file
mode check and never includes them in task payloads, events, or evidence. Before starting Codex it
requires the exact existing `<HOST_PROBE_WORKSPACE_ROOT>/<issue identifier>` directory to remain
inside the configured root and be readable and writable. It does not prepare or repair that
directory or its toolchain.

The process registers one `local-host` session, claims one host-only assignment, and runs the
operator launcher from the verified workspace. It heartbeats every 5 seconds against the Panel's
30-second lease and maintains its own 30-second conservative deadline. Only a matching renewal in
the heartbeat response extends that deadline. If terminal acknowledgement is lost, it retains the
assignment and retries the same event ID until the Panel acknowledges it or definitively fences the
session. Stop the process or rotate its token only when no host assignment is active; crash cleanup
of any remaining host process is an operator responsibility.

## Preflight and credentials

Copy `.env.example` to the ignored `.env`. Base Compose defaults to the checked-in exact local image
tag and source revision and builds from the checkout. Published Compose removes that build and
requires an immutable `ghcr.io/vikingmew/symphony-execution-worker` SHA tag or digest. Select it
from the same publication as `SYMPHONY_IMAGE` and set its full commit in
`SYMPHONY_EXECUTION_WORKER_SOURCE_REVISION`.
Set `SYMPHONY_EXECUTION_WORKER_CODEX_AUTH_FILE` in the ignored `.env` to the host's existing Codex
`auth.json` file. The required interpolation and `bind.create_host_path: false` make a missing or
incorrect source fail deployment instead of creating a directory. The override is not a default
Compose filename and is never loaded implicitly; commands that run the worker must name it.

This shares the host's account-level Codex login, so the worker receives every permission available
to that login. If the host and worker refresh concurrently, one side can fail a single call after
the other rotates the refresh state; its next call reads the updated shared file and recovers. The
older `auth.json` in `execution_worker_codex` is left in place but is hidden by the deeper bind while
the override is loaded.

Give the worker the Panel registration token, a repository push/PR token, and the existing
`LINEAR_API_KEY` credential. Never set
`DATABASE_URL` or `POSTGRES_*` on `execution-worker`.

Provide the repository token as `GH_TOKEN` or `GITHUB_TOKEN` with clone and push permission for the
configured repository. The image's `/etc/gitconfig` rewrites the exact GitHub SCP-style prefix to
HTTPS and delegates credentials to `gh`; do not inject `GIT_CONFIG_*`, GitHub `known_hosts`, or SSH
host-key policy for that URL form. Other hosts and SSH URL forms retain their normal SSH semantics.

The worker joins `worker_control` to reach only `http://symphony:4000/api/worker/v1/*`; it does not
join the database network. Its `worker_egress` network must be restricted by the deployment
firewall or the configured HTTP proxy to Codex, the configured Git/PR host, Linear, Hex,
Debian and GitHub release registries required to build this repository. The Codex image install
uses the GitHub release registry and does not require npm registry egress.
Set `SYMPHONY_EXECUTION_WORKER_NO_PROXY` only to the Panel service and loopback names. Treat an
unrestricted `worker_egress` network as a failed production preflight.

Validate without printing substituted secrets:

```bash
grep -Eq '^SYMPHONY_WORKER_REGISTRATION_TOKEN=.+$' .env
docker compose -f compose.yaml -f compose.host-override.yaml --env-file .env --profile execution-worker config --quiet
docker compose -f compose.yaml -f compose.host-override.yaml --env-file .env --profile execution-worker build execution-worker
docker compose -f compose.yaml -f compose.host-override.yaml --env-file .env run --rm --no-deps --entrypoint sh execution-worker -lc '
  test "$(id -u)" = 10002 &&
  test "$SYMPHONY_ROLE" = worker &&
  test -z "$DATABASE_URL" && test -n "$LINEAR_API_KEY" &&
  command -v codex && command -v codex-code-mode-host && command -v gh && command -v git && command -v make && command -v mise &&
  command -v mix && command -v elixir && command -v erl &&
  mise --version && mise exec -- mix --version
'
```

The image installs mise `2025.8.16` and links its preinstalled Erlang `28` and Elixir
`1.19.5-otp-28` runtimes at build time. Runtime setup never downloads a language toolchain.
It installs Codex `0.177.3` directly from the official Linux musl archive: `amd64` selects
`x86_64-unknown-linux-musl` with SHA-256
`bd983f2a0525cef736287e86eccc741b51867252eea891ecc2967ad6c83e191a`, while `arm64` selects
`aarch64-unknown-linux-musl` with SHA-256
`88db59695c8cf9637ae9ac9978e037d969d11c1d862f7e26847af44803746080`. Upgrades update the root
`CODEX_VERSION` and all four CLI/host architecture checksum arguments together before publication.

The bundled `codex-code-mode-host` enables dynamic/code-mode tools, including Linear tools.
It uses `codex-code-mode-host-${codex_target}.tar.gz` from the same
`rust-v${CODEX_VERSION}` release: `x86_64-unknown-linux-musl` uses
`CODEX_CODE_MODE_AMD64_SHA256=f3a06d6cbb093796a7bb05e4fd5bf49830f4f4f7c1ad1370bf3d6a19132512ce`,
and `aarch64-unknown-linux-musl` uses
`CODEX_CODE_MODE_ARM64_SHA256=2e90adae0a2d48c4527bb0d66a6cd7cf7d9597ec6c84141777370033cd014dbe`.
The archive is checksum-verified before extraction and installed with mode 755 at
`/usr/local/bin/codex-code-mode-host`. CI smoke asserts `command -v codex-code-mode-host`
for every Codex-capable image while retaining the Node.js/npm/npx absence checks.

`MIX_HOME`, `HEX_HOME`, `MISE_CACHE_DIR`, and `XDG_CACHE_HOME` all point into the writable
`/worker/cache` volume;
project build output remains in the writable `/worker/workspaces` volume while the root filesystem
stays read-only. The `/tmp` tmpfs permits execution for native libraries and test helpers created
by project quality gates. External publication CI owns the non-root image smoke and an in-image
`make all`; Symphony implementation agents only run static configuration/source validation.

The explicit token check keeps the base Compose model valid for centralized-only deployments while
failing the worker preflight before container startup when its registration credential is absent.

Inspect the image ID/digest locally with `docker image inspect --format '{{.Id}} {{index
.RepoDigests 0}}' "$SYMPHONY_EXECUTION_WORKER_IMAGE"`; record identifiers, never the full
environment or rendered Compose output.

## Deploy, rotate, and inspect

For a published deployment, use the base, worker-release, and host override files with matching
immutable Panel and worker references through the deployment entry point. The release shape selects worker execution for the Codex-free
Panel; the host override supplies the live auth file; the execution-worker profile remains opt-in.
Use the deployment entry point so it loads the complete release file set and real service names:

```bash
scripts/deploy.sh deploy 0123456789abcdef0123456789abcdef01234567
```

For a centralized local Panel with an opt-in worker, use only the base and host override files:

```bash
docker compose -f compose.yaml -f compose.host-override.yaml --env-file .env up -d postgres migrate symphony
docker compose -f compose.yaml -f compose.host-override.yaml --env-file .env --profile execution-worker up -d execution-worker
docker compose -f compose.yaml -f compose.host-override.yaml --env-file .env ps
curl --fail http://127.0.0.1:${SYMPHONY_DASHBOARD_PORT:-4000}/health/ready
```

Open `/workers` and retain the worker/session ID, protocol/runtime identity, heartbeat time, and
available slots. A healthy idle worker has no claim until new work is routed to worker mode. To
rotate the registration or repository credential, stop the worker, replace only that value in
`.env`, revoke the old token at its issuer, and recreate the service. Rotating the shared
registration token also requires
recreating the Panel.

## End-to-end verification record

Use a real Symphony issue for this repository. Route only new work by setting
`SYMPHONY_EXECUTION_MODE=worker` and recreating the Panel; then dispatch the issue normally. Retain
this redacted record from `/workers`, `/runs/<id>`, Git, the PR host, and Linear:

```text
date; project_id; issue identifier/stable ID; run_id/run_attempt
task_id; lease_id/lease_attempt; worker/session; image digest; worker source revision
resolved source revision; ordered gate: make all / status / exit / duration
branch; commit; PR; allowed Linear transition; terminal event/time
workspace cleanup or quarantine result; external-write idempotency result
```

Success requires `make all` to pass inside the worker before the structured `handoff` writeback, one terminal completion, the
expected branch/commit/PR and allowed Linear update, and removal of the successful lease workspace.
Do not retain credentials, Compose output, prompts, or raw logs. Redact URLs containing user info,
headers, tokens, repository credentials, prompt text, and local file contents; keep only bounded
error summaries and identifiers.

## Cancellation drill

To stop new claims and admissions without interrupting the current assignment, run:

```bash
scripts/listening-off.sh https://panel.example.test
```

For an authenticated Panel, set `SYMPHONY_PANEL_COOKIE_FILE` to a curl cookie jar. The script is
idempotent: it posts `{"mode":"off"}` to `/api/v1/control/listening`, verifies the response, and
prints `not_listening`. Existing assignments continue. Use the existing cancel-current control for
the selected project, or force-stop when listening must be disabled and the current assignment must
also be cancelled.

Start a task with a deliberately long non-handoff phase and use **Cancel** for its active task on
`/workers`. Record cancellation observation time, last phase, terminal state, grace-period timing,
descendant-reaping result, and cleanup/quarantine path status. Verify no later phase event appears,
the lease process group and descendants stop within the configured command grace period, the task
is cancelled/reconciled, and no PR or Linear handoff is newly performed. Inspect only metadata:

```bash
docker compose --env-file .env exec execution-worker sh -lc '
  find /worker/workspaces /worker/logs -mindepth 1 -maxdepth 4 -printf "%y %p\n"
'
```

## Crash, expiry, and duplicate drill

During an active task, force a worker loss with `docker compose --env-file .env kill
execution-worker`. Wait beyond the lease window and verify Events records `run.orphaned` while the
Linear issue and running row remain unchanged. Record an explanatory Linear comment, move the issue
to `Todo`, then recreate the worker and allow one explicit claim. Verify the old run first becomes
failed with `assignment_expired` evidence and exactly one new run and assignment are created.

After recovery completes, replay the old lease's saved terminal request and the current terminal
request through the worker-v1 endpoint using a scrubbed test client. Both must be rejected or
idempotent: the old lease cannot mutate the current result, the current task has one terminal
transition, and the existing branch/commit/PR/Linear references are reported rather than created
again. Retain HTTP status/error codes and persisted event IDs, not request authorization or bodies.

## Cleanup and rollback

Successful workspaces disappear after reporting. Failed/cancelled work is quarantined under the
separate workspace/log volumes until `SYMPHONY_EXECUTION_WORKER_RETENTION_SECONDS`; cache eviction
uses its separate byte and age limits. Investigate escapes, secrets, orphan descendants, skipped
validation, repeated lease loss, capacity loss, or divergent handoff as rollback triggers.

Rollback affects new work only and preserves PostgreSQL runs, tasks, leases, sessions, and events:

For a published rollback, first select a previously recorded matching pair of image references and
set `SYMPHONY_EXECUTION_WORKER_SOURCE_REVISION` to that worker image's full commit. Keep the same
three-file form; the host override is not loaded automatically.

```bash
scripts/deploy.sh deploy 0123456789abcdef0123456789abcdef01234567
# set SYMPHONY_EXECUTION_MODE=centralized in .env
scripts/deploy.sh check 0123456789abcdef0123456789abcdef01234567
```

Verify the worker has no new heartbeat/claim, the Panel is ready, existing history remains visible,
and a newly dispatched disposable task uses centralized execution. Named worker volumes are
preserved; do not use `docker compose down -v`.

## Default-mode decision — 2026-08-28

Retain `centralized` as the default and keep the HTTP worker opt-in. The checked-in deployment and
automated contracts are necessary but are not operational evidence: this repository has not yet
recorded the credentialed success, cancellation, lease-expiry recovery, duplicate-delivery, and
rollback drills described above. Switching the default before those gates pass would risk stalled
work or divergent handoff. A later decision may route only new work to `worker` after one redacted
record demonstrates every gate; centralized rollback remains required.
The Panel periodically expires stale worker sessions and assignments. A worker keeps a completed
assignment in its heartbeat while retrying terminal delivery. Panel 503 responses do not exhaust or
discard that pending terminal; the worker uses the fixed lifecycle interval until acceptance.
Reconciliation records an assignment-less run beyond its lease window as an orphan signal but does
not change Linear or the run. Late events remain fenced by worker, session, and assignment identity.
