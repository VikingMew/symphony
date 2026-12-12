---
title: Compose and PostgreSQL Operations
genre: guide
domain: [deployment, operations, persistence]
status: current
language: en
updated: 2026-10-03
owner: compose.yaml
---

# Compose and PostgreSQL Operations

This is the source of truth for the supported self-hosted Symphony stack and for the one-way
legacy SQLite cutover. The stack runs PostgreSQL, a one-shot migration release, and the Symphony
OTP release. An opt-in `execution-worker` profile deploys the trusted worker-v1 HTTP runtime; it is
distinct from the SSH `worker` Docker target. PostgreSQL is reachable only on the internal Compose
network. The Panel and execution worker have separate egress networks and share only an internal
control network.

## Supported file sets

| Path | Files | Caller | Panel service/container | Worker service/container | Profile |
| --- | --- | --- | --- | --- | --- |
| Centralized local Panel | `compose.yaml` | local development | `symphony` / `symphony-symphony-1` | none | none |
| Centralized Panel with opt-in worker | `compose.yaml` + `compose.host-override.yaml` | local operator | `symphony` / `symphony-symphony-1` | `execution-worker` / `symphony-execution-worker-1` | `execution-worker` |
| Published worker stack | `compose.yaml` + `compose.worker-release.yaml` + `compose.host-override.yaml` | `scripts/deploy.sh` for deploy, rollback, and check | `symphony` / `symphony-symphony-1` | `execution-worker` / `symphony-execution-worker-1` | `execution-worker` |

`compose.worker-release.yaml` is the release shape layer: it removes builds, requires immutable
images, selects worker mode, and replaces only the published Panel volumes. `compose.host-override.yaml`
is shared by both worker paths and may contain machine-specific binds, paths, or ports; this
repository uses it only for the worker `auth.json` bind. It must not define images, builds, pull
policy, services, profiles, execution mode, networks, or release volume replacement. The centralized
Panel retains `codex_home` in both local paths; the published Panel does not.

## Container Control-Plane Boundary

This document owns the Compose container-control-plane contract. The `migrate`, `symphony`
(Panel), and `execution-worker` services consume application images; they never control the host
container engine or orchestrate other containers:

- Their final runtime images do not install or invoke Docker, Docker Compose, Buildx, Podman,
  Nerdctl, or equivalent container-engine CLIs.
- They do not mount `/var/run/docker.sock`, `/run/docker.sock`, or an equivalent engine socket.
- They do not use `privileged: true` or equivalent container-control permissions. They remain
  non-root with read-only filesystems, `no-new-privileges:true`, and all capabilities dropped.
- They do not run a Docker daemon, another container engine, or nested Compose inside a service.
  The Panel exposes no container-management UI, API, or setting.

Symphony agents may statically read Dockerfiles, Compose YAML, and image-publication CI, but their
refinement and implementation validation must not invoke a container engine, depend on its daemon
or socket, or build, pull, run, push, inspect, or publish images. A required task input that
conflicts with this rule is persisted as a blocker and fails closed through the existing
`blocking_decision` / `Blocked` workflow; it is not skipped while the task proceeds to delivery.

Configure each project through Settings (or Settings / Import for a package file) before starting
the Panel. PostgreSQL stores one installation-wide `app_settings["instance_workflow"]` value and one
minimal tracker/project workflow slice per project; the project row separately owns its Linear slug
and repository/source settings. Both workflow scopes are required before dispatch. Direct SQL updates
to either store are unsupported. The package under `docs/examples/` is example and import material,
not a synchronization source.

Image building, image-level verification, and publication belong to dedicated external CI; this
repository uses `.github/workflows/publish-image.yml`. Human operators may run the documented
build, pull, Compose deployment, migration, and rollback commands from the host shell. Those host
operations do not grant the Compose services a container control plane.

## Environment and Credentials

Copy the template and replace every `change-me` value:

```bash
cp .env.example .env
chmod 600 .env
```

`.env` is ignored by git. Never bake tokens into the image or render the substituted Compose
configuration into a persistent file.
`POSTGRES_*` configures the PostgreSQL container. Symphony itself receives one `DATABASE_URL`;
there is no second application database model. If the password contains URL-significant
characters, percent-encode it in `DATABASE_URL`.

The environment reference covers PostgreSQL, Linear, OpenAI/Codex, GitHub, dashboard auth,
worker registration, SSH, reverse-proxy settings, release `SECRET_KEY_BASE`, and upper/lower-case
proxy variables. Prefer a password hash over a plaintext dashboard password. Use either `GH_TOKEN`
or `GITHUB_TOKEN`, not both, unless their precedence is intentional.

In the default centralized deployment, the Panel owns local execution as well as control. Its
image therefore contains the standalone Codex binary, declares `CODEX_HOME`, and mounts the
`codex_home` named volume. GitHub CLI and SSH state also use named volumes:

```bash
docker compose run --rm symphony codex login
docker compose run --rm symphony gh auth login
docker compose run --rm symphony ssh-keygen -t ed25519
```

The published Panel is the worker-mode control plane. Publication builds the `symphony` target
with `SYMPHONY_EMBED_CODEX=false`, and `compose.worker-release.yaml` fixes
`SYMPHONY_EXECUTION_MODE=worker` while replacing the Panel mounts without `codex_home`. That image
contains no Codex binary, `CODEX_HOME`, or Codex OAuth volume. The
separately published `execution-worker` image owns execution, keeps Codex and `CODEX_HOME`, and
mounts `execution_worker_codex` for configuration, logs, and session data. The non-default
`compose.host-override.yaml` additionally binds the existing host Codex `auth.json` named by
`SYMPHONY_EXECUTION_WORKER_CODEX_AUTH_FILE` over the deeper
`/home/symphony/.codex/auth.json` path. The required interpolation and
`bind.create_host_path: false` make a missing source an explicit deployment error. Compose does not
load this override automatically.

The bind shares the host's account-level Codex login, so the worker has the same permissions and
compromise exposure as that login. Concurrent host and worker refreshes can make one side's single
call fail; its next call reads the rotated state from the shared file and recovers. The named
volume's older `auth.json` remains untouched and is hidden only while the deeper bind is active.

Token environment variables are an alternative to interactive `gh` authentication. For GitHub,
`gh` uses `GH_TOKEN` before `GITHUB_TOKEN`. The `symphony`, SSH `worker`, and `execution-worker`
images share system Git config that installs a GitHub-scoped `gh auth git-credential` helper and
rewrites `git@github.com:owner/repo.git` to the token-free
`https://github.com/owner/repo.git` form. The helper resolves credentials only when Git
authenticates; no token is written to a repository URL, Git config, image layer, or workspace.
Because this static configuration lives in `/etc/gitconfig`, private clones work with an otherwise
fresh workspace volume, and read-only services never seed home or workspace paths with Git
credentials. Workers need a repository token with clone/push access, but do not need external Git
config or GitHub SSH host-key injection. SSH URLs for hosts other than `github.com` remain SSH.

The service process must see working `gh` credentials because PR lookup/creation and Git bootstrap
and push happen at the Symphony boundary. Codex app-server children intentionally receive neither
`GH_TOKEN` nor `GITHUB_TOKEN`; this prevents an agent turn from inheriting the service's GitHub
credential while leaving bootstrap and PR handoff authenticated.

## Local Build and First Start

Validate the model before changing containers:

```bash
docker compose --env-file .env config --quiet
```

The quiet form validates interpolation and structure without printing substituted secrets. The
checked-in `compose.yaml` and `.env.example` contain placeholders, not credentials. The worker
profile and its failure drills are operated through
[Trusted HTTP Execution Worker Operations](execution-worker-operations.md).

Build and verify the release image:

```bash
docker compose build
docker compose run --rm --no-deps symphony sh -lc '
  id && test "$(id -u)" != 0 &&
  command -v codex-code-mode-host && codex --version && gh --version && git --version && ssh -V && rg --version &&
  mise --version && mix --version && elixir --version && erl -version && make --version &&
  test ! -e /app/mix.exs && test ! -d /app/config && test ! -d /app/test
'
```

Inspect the credential wiring without expanding Compose environment values or asking Git to fill a
credential:

```bash
docker compose run --rm --no-deps symphony sh -lc '
  git config --system --get-all credential.https://github.com.helper
  git config --system --get-all url.https://github.com/.insteadOf
'
```

The expected values are `!gh auth git-credential` and `git@github.com:`. Use `docker compose
config --quiet`, not `docker compose config`, in diagnostics where substituted secrets could be
printed. Never use `git credential fill` as a display command because its output can contain the
resolved credential.

The Dockerfile defaults the shared `CODEX_VERSION` build argument to the exact supported Codex
CLI release, `0.177.3`. Its standalone-binary stage maps `amd64` to
`x86_64-unknown-linux-musl` with SHA-256
`bd983f2a0525cef736287e86eccc741b51867252eea891ecc2967ad6c83e191a` and `arm64` to
`aarch64-unknown-linux-musl` with SHA-256
`88db59695c8cf9637ae9ac9978e037d969d11c1d862f7e26847af44803746080`. It verifies the selected
official release archive before extraction and installs `/usr/local/bin/codex` and
`/usr/local/bin/codex-code-mode-host`. The default
`symphony` build, SSH `worker`, and `execution-worker` targets copy both files; the Codex packaging
adds no Node.js, npm, npx, or JavaScript wrapper. `SYMPHONY_EMBED_CODEX` defaults to `true` so local
centralized builds retain their local-worker toolchain; only the published worker Panel sets it to
`false`. Override these pins only as one explicit, validated image change.

The bundled `codex-code-mode-host` enables dynamic/code-mode tools, including Linear tools.
It uses `codex-code-mode-host-${codex_target}.tar.gz` from the same
`rust-v${CODEX_VERSION}` release: `x86_64-unknown-linux-musl` uses
`CODEX_CODE_MODE_AMD64_SHA256=f3a06d6cbb093796a7bb05e4fd5bf49830f4f4f7c1ad1370bf3d6a19132512ce`,
and `aarch64-unknown-linux-musl` uses
`CODEX_CODE_MODE_ARM64_SHA256=2e90adae0a2d48c4527bb0d66a6cd7cf7d9597ec6c84141777370033cd014dbe`.
The archive is checksum-verified before extraction and installed with mode 755 at
`/usr/local/bin/codex-code-mode-host`. CI smoke asserts `command -v codex-code-mode-host`
for every Codex-capable image while retaining the Node.js/npm/npx absence checks.

Those three Codex-capable targets also inherit one build-time toolchain stage. It pins mise to
`2025.8.16` and the base image to Elixir `1.19.5-otp-28`; `mise.toml` remains the project contract
for Erlang `28` and Elixir `1.19.5-otp-28`. The stage links the already installed language runtime
into mise's immutable `/opt/mise` data tree, so `mise exec` resolves the project versions without
a runtime download. Mix, Hex, mise, and XDG-aware build-tool caches use
`/data/workspaces/.cache` for the Panel,
`/workspace/.cache` for the SSH worker, and `/worker/cache` for the HTTP execution worker. These
paths are inside the targets' existing writable workspace/cache boundaries and remain writable
when Compose mounts the root filesystem read-only. The Panel and execution worker mount `/tmp`
with execution enabled because workspace quality gates may create native libraries or executable
test helpers there; migration keeps the default non-executable temporary mount.

External `publish-image` CI builds and checks the centralized and Codex-free Panel variants plus
the two worker targets, and publishes the Codex-free `symphony` and Codex-capable
`execution-worker` targets to separate GHCR repositories in one run. It verifies command discovery for
`mise`, `mix`, `elixir`, `erl`, and `make` as a non-root user with a read-only root filesystem, then
runs `mise exec -- mix --version` in the `execution-worker` workspace. Publish formatting is a
non-blocking diagnostic; the blocking `quality` workflow owns remediation. Agent-side
implementation validation is limited to static source/config tests and local source gates; it
must not reproduce these image-level checks with a container engine.

Start the stack:

```bash
docker compose up -d
docker compose ps
docker compose logs migrate
curl --fail http://127.0.0.1:${SYMPHONY_DASHBOARD_PORT:-4000}/health/live
curl --fail http://127.0.0.1:${SYMPHONY_DASHBOARD_PORT:-4000}/health/ready
```

Compose waits for `pg_isready`, requires the migration container to exit successfully, then starts
Symphony. `/health/live` proves HTTP is serving; `/health/ready` also proves persistence is
reachable and reports `checks.migrations: "current"`. An empty but migrated database reports
setup-required while keeping Settings available. A mismatch has no HTTP surface because startup
exits first; inspect the searchable `Migration startup check status=mismatch` or `status=failed`
log.

Run migrations explicitly when diagnosing or before a controlled start:

```bash
docker compose up -d postgres
docker compose run --rm migrate
```

## Published Multi-architecture Image

Successful `main`, release-tag (`vMAJOR.MINOR.PATCH[-prerelease]`), and manually dispatched image
workflows publish `ghcr.io/vikingmew/symphony` and
`ghcr.io/vikingmew/symphony-execution-worker` for exactly `linux/amd64` and `linux/arm64` in one
run. Both always receive `sha-<full commit SHA>`. A release-tag push also adds that exact,
overwrite-protected release tag to both repositories. The workflow never creates or updates a
Symphony `latest` tag.

Use matching immutable full-SHA tags or recorded digests from the same successful workflow run.
Before pulling or starting services, verify that the selected full commit was reviewed and that its
required CI checks passed. Set `SYMPHONY_EXECUTION_WORKER_SOURCE_REVISION` to that exact full commit
SHA. The release shape removes all application builds and requires both references; the worker
profile remains opt-in. Pulling, backup, migration, switching, and checking are owned by the
deployment entry point:

```bash
export SYMPHONY_IMAGE=ghcr.io/vikingmew/symphony:sha-0123456789abcdef0123456789abcdef01234567
export SYMPHONY_EXECUTION_WORKER_IMAGE=ghcr.io/vikingmew/symphony-execution-worker:sha-0123456789abcdef0123456789abcdef01234567
export SYMPHONY_EXECUTION_WORKER_SOURCE_REVISION=0123456789abcdef0123456789abcdef01234567
scripts/deploy.sh deploy 0123456789abcdef0123456789abcdef01234567
```

Never bypass the deployment entry point for a published pull, migration, start, or rollback.
It always loads `compose.yaml + compose.worker-release.yaml + compose.host-override.yaml`, the
`execution-worker` profile, and the real services `symphony` and `execution-worker`.
`compose.host-override.yaml` is not loaded automatically. The release shape requires one immutable
`SYMPHONY_IMAGE` for both `migrate` and `symphony`, so there is no published path that can silently
fall back to `symphony:local`. Panel startup compares the migrations in that
image with the complete `schema_migrations` set before any business child starts. Pending and
image-unknown applied versions both fail startup without writing schema changes.

Public GHCR packages allow anonymous pulls. If this package is private, authenticate with a GitHub
token that has `read:packages` before pulling; do not put the token in `.env` or Compose:

```bash
printf '%s' "$GHCR_TOKEN" | docker login ghcr.io -u YOUR_GITHUB_USER --password-stdin
```

Inspect the immutable reference and verify its platforms without pulling either image:

```bash
docker buildx imagetools inspect "$SYMPHONY_IMAGE"
docker buildx imagetools inspect "$SYMPHONY_EXECUTION_WORKER_IMAGE"
docker buildx imagetools inspect --raw "$SYMPHONY_IMAGE" |
  jq -r '.manifests[].platform | "\(.os)/\(.architecture)"' | sort -u
```

After deployment, inspect the running Panel and execution-worker services and confirm that each uses
the selected immutable tag or digest. Confirm Panel readiness and execution-worker health before
declaring the deployment complete. Roll back by changing both immutable references and the worker
source revision to a previously recorded matching publication. The workflow summary records each
image's digest, immutable tags, and verified platforms, then runs the release version command under
both platform variants through QEMU.

## Daily Operations

```bash
docker compose ps
docker compose logs --tail=200 -f symphony
docker compose logs --tail=200 postgres
docker compose stop
docker compose start
```

`docker compose down` removes containers and networks but preserves named volumes. Never use
`docker compose down -v` unless intentionally deleting PostgreSQL data, workspaces, logs, and
credential state.

The container paths are stable:

| Data | Container path | Volume |
| --- | --- | --- |
| PostgreSQL cluster | `/var/lib/postgresql/data` | `postgres_data` |
| Logs | `/data/logs` | `symphony_logs` |
| Workspaces | `/data/workspaces` | `symphony_workspaces` |
| Codex state (centralized Panel only) | `/home/symphony/.codex` | `codex_home` |
| Codex configuration, logs, and sessions (execution worker) | `/home/symphony/.codex` | `execution_worker_codex` |
| Live Codex login (execution worker) | `/home/symphony/.codex/auth.json` | host file from `SYMPHONY_EXECUTION_WORKER_CODEX_AUTH_FILE` |
| GitHub CLI state | `/home/symphony/.config/gh` | `gh_config` |
| SSH state | `/home/symphony/.ssh` | `ssh_home` |

Workflows imported from a host may contain host-only workspace paths. Before enabling
listening, change the active workflow workspace root to `/data/workspaces` and verify repository,
hook, SSH, and worktree paths are container-visible.

Runtime / Agents Save and confirmed Settings / Import validate the expanded Panel-local
`workspace.root` before persistence. In this Compose topology `/data/workspaces` is the writable Panel root; a host
path such as `~/code/symphony-workspaces` expands inside the Panel and is rejected when it cannot
be accessed, created, or written. This gate is separate from the execution worker's
`/worker/workspaces` lease root. The complete contract is owned by
[Workspace Source Layout 设计](workspace-source-layout-design.md#workspace-root-有效性门禁).

## Legacy Instance Workflow Reconciliation

The first upgrade containing the legacy convergence migration rewrites every project workflow to
its tracker/project slice and removes the obsolete project hook columns in the same transaction.
If all effective instance candidates are equal, the migration installs that singleton. If no
candidate exists, or if candidates differ, the Panel remains setup-required and dispatch stays
off. The temporary conflict record is inspection/reconciliation data only and is never runtime
configuration.

The measured five-project installation enters the conflict path: `ccrr`, `default`, `koroni`, and
`quickpython` share one candidate while `symphony` differs. Use this rollout order:

1. Back up PostgreSQL, deploy the new artifact, and run its migration release.
2. Before selecting anything, run the release-safe status command from that same OTP artifact:

```bash
/app/bin/symphony eval 'SymphonyElixir.Release.reconcile_legacy_instance_workflow!()'
```

It prints `zero`, `converged`, or `conflict`. Conflict output lists every differing dotted path and
every contributing project ID/slug. Status-only invocation does not mutate either setting.

3. For conflict, select exactly one printed stored slug. The command prints the same status and
contributors before mutation:

```bash
SYMPHONY_RECONCILE_PROJECT=symphony \
  /app/bin/symphony eval 'SymphonyElixir.Release.reconcile_legacy_instance_workflow!()'
```

An unknown slug or transaction failure leaves the whole temporary record and absent singleton
unchanged for retry. Success atomically writes `instance_workflow` and deletes the temporary value;
a later invocation reports the typed already-converged result.

4. If the Panel is already running, wait for its existing one-second workflow refresh to publish
the singleton/project compositions. Otherwise start it from the converged database. Inspect the
running VM, not the release eval VM:

```bash
/app/bin/symphony rpc 'SymphonyElixir.WorkflowStore.current_with_source() |> IO.inspect()'
```

5. Reconciliation deliberately does not restore listening. After the snapshot is no longer
setup-required, enable listening through the supported control and verify the next cycle fetches
and dispatches an eligible candidate:

```bash
/app/bin/symphony rpc 'SymphonyElixir.Orchestrator.start_listening() |> IO.inspect()'
```

Do not choose by row order, display name, or timestamp, and do not read a legacy project row or the
temporary record as a fallback.

## Upgrade and Rollback

Before an upgrade, take a PostgreSQL backup and retain the prior image tag:

```bash
docker compose exec -T postgres sh -lc \
  'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc' \
  > "symphony-$(date +%Y%m%d-%H%M%S).dump"
docker image tag symphony:local symphony:rollback
docker compose build --pull
```

When an upgrade changes `Dockerfile:4` `ARG CODEX_VERSION`, update the matching official release
digests in `CODEX_AMD64_SHA256`, `CODEX_ARM64_SHA256`,
`CODEX_CODE_MODE_AMD64_SHA256`, and `CODEX_CODE_MODE_ARM64_SHA256` in the same change.
Include both the CLI and host archives from that release in the version/checksum checklist.
Confirm that the
`amd64` asset remains `x86_64-unknown-linux-musl` and the `arm64` asset remains
`aarch64-unknown-linux-musl`, then complete this checklist before starting the upgraded services.
`CODEX_IMAGE` must be the Codex-capable image built from that change: `symphony:local` for the
centralized local build, or the immutable execution-worker image for a published deployment. This
is the pin/catalog consistency checklist established by SYM-114; the release version, both archive
checksums, capture, catalog re-derivation, static comparison, and selector checks remain one
upgrade unit.

1. Record the CLI version from the target image and retain the output with the upgrade evidence:

```bash
export CODEX_IMAGE=symphony:local
mkdir -p tmp/codex-catalog
docker run --rm --entrypoint codex "$CODEX_IMAGE" --version \
  | tee tmp/codex-catalog/version.txt
```

2. Use that same image to initialize `codex app-server`, request the complete visible model list,
   and retain its raw JSON-lines response:

```bash
{
  printf '%s\n' '{"id":1,"method":"initialize","params":{"capabilities":{"experimentalApi":true},"clientInfo":{"name":"symphony-model-catalog","title":"Symphony Model Catalog","version":"0.1.0"}}}'
  printf '%s\n' '{"method":"initialized","params":{}}'
  printf '%s\n' '{"id":2,"method":"model/list","params":{"includeHidden":false,"limit":100}}'
} | docker run --rm -i --entrypoint codex "$CODEX_IMAGE" app-server \
  | tee tmp/codex-catalog/model-list.jsonl
```

3. Update `SymphonyElixir.Codex.ModelCatalog` from the captured evidence: set `codex_version` to
   the recorded `codex --version`, replace the model rows with the `model/list` rows, and replace
   each row's `supported_reasoning_efforts` with `supportedReasoningEfforts` from that response.
   Revalidate the separately declared Symphony product default model and effort against those raw
   rows; do not rewrite a row's Codex-reported default to express product policy.
4. Against the same initialized target app-server, submit and retain one accepted turn for every
   model x effort pair that remains in the catalog. Remove every pair that returns an app-server
   rejection; do not leave an unaccepted pair available to Settings.
5. In the same pull request, update the catalog evidence in `docs/spec-workflow-config.md` with the
   recorded `codex-cli` version and schema-generation command. Run the deployment source test that
   extracts `ARG CODEX_VERSION` and compares it with `ModelCatalog.source_evidence().codex_version`.

After the catalog checks pass, start the upgraded services:

```bash
docker compose up -d
```

6. Save one non-default model and reasoning-effort pair through `/settings/runtime` or
   `/settings/import`, reload Runtime to confirm the selectors, trigger the next issue turn, and
   confirm its `turn/start.params` contains that exact `model` and `effort`.

The migration job runs before the new service. Verify both health endpoints and recent
project/run/event state. To roll application code back, restore the prior image tag in Compose (or
retag `symphony:rollback`), then start it only if its migration compatibility is understood. If a
database restore is required, stop Symphony first and use the procedure below.

For a published-image deployment, run the deployment entry point with the target SHA. It keeps the
same three-file release set and replaces only the immutable
reference. Pull before migration so Compose cannot fall back to a local build:

```bash
export SYMPHONY_IMAGE=ghcr.io/vikingmew/symphony:v1.2.3
scripts/deploy.sh deploy 0123456789abcdef0123456789abcdef01234567
```

To roll application code back, restore the previously recorded version/SHA tag or digest and run
the same pull and start commands. Confirm migration compatibility first; schema migrations are not
reversed by selecting an older image. Never rebuild an old commit or use `latest` as the rollback
artifact because base images and upstream release assets can change independently.

## PostgreSQL Backup and Restore

Create and inspect a custom-format dump:

```bash
docker compose exec -T postgres sh -lc \
  'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc' > symphony.dump
docker compose exec -T postgres pg_restore --list < symphony.dump | head
```

Restore into a new database so the current one remains available for rollback:

```bash
docker compose stop symphony
docker compose exec -T postgres sh -lc \
  'createdb -U "$POSTGRES_USER" symphony_restore'
docker compose exec -T postgres sh -lc \
  'pg_restore -U "$POSTGRES_USER" -d symphony_restore --exit-on-error' < symphony.dump
```

Update `DATABASE_URL` to the restored database, rerender `docker compose config`, run the migration
service, and start Symphony. Compare all application-table counts and inspect the active workflow,
recent runs, and recent events before enabling listening. Roll back by restoring the prior
`DATABASE_URL`; do not overwrite the original database during verification.

## Legacy SQLite Cutover

Cutover requires a maintenance window. The SQLite source is import-only and the PostgreSQL target
must already be migrated and contain zero application rows.

### 1. Preflight and write freeze

1. Record the current application artifact/version and SQLite path.
2. Verify enough disk space and confirm `sqlite3`, `pg_dump`, and `psql` are available.
3. Stop the SQLite-capable Symphony process and confirm no process has the database open.
4. Create a consistent backup while stopped:

```bash
sqlite3 /absolute/path/symphony.db ".backup '/absolute/path/symphony.cutover.db'"
sqlite3 -readonly /absolute/path/symphony.cutover.db "PRAGMA quick_check"
```

Retain the original database, the cutover backup, and the prior SQLite-capable application
artifact. Do not copy live `-wal` or `-shm` files; the importer refuses a source with those
sidecars.

### 2. Prepare an empty PostgreSQL target

Set `POSTGRES_*` and `DATABASE_URL` in `.env`, then:

```bash
docker compose up -d postgres
docker compose run --rm migrate
docker compose exec -T postgres sh -lc \
  'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT COUNT(*) FROM projects"'
```

The application-table count must be zero. Migration rows in `schema_migrations` are expected.

### 3. Import and verify

Mount only the directory containing the stopped backup, read-only:

```bash
docker compose run --rm --no-deps \
  -v /absolute/path:/cutover:ro \
  -e SQLITE_BACKUP_PATH=/cutover/symphony.cutover.db \
  symphony /app/bin/symphony eval 'SymphonyElixir.Release.import_sqlite!()'
```

The command imports users, projects, tracker configs, the active legacy workflow for each project, issues, runs, agent
turns, workspaces, events, app settings, workers, sessions, tasks, and leases in dependency order.
It prints and verifies a row count for every table inside one PostgreSQL transaction. Any source
schema error, invalid JSON, foreign-key error, count mismatch, or non-empty target rolls back the
import.

Verify independently:

```bash
docker compose exec -T postgres sh -lc \
  'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT project_id, source, updated_at FROM workflows ORDER BY project_id"'
docker compose exec -T postgres sh -lc \
  'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT status, COUNT(*) FROM runs GROUP BY status ORDER BY status"'
docker compose exec -T postgres sh -lc \
  'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc' > post-cutover.dump
```

Review Settings without enabling listening. Confirm current workflows, project repository
URLs/default branches, `/data/workspaces`, hooks, SSH hosts, credentials, recent run/event history,
and worker/task state.

### 4. Switch or roll back

Start the PostgreSQL release and verify `/health/live` and `/health/ready`. The Orchestrator starts
in `not_listening` mode after every restart; after the health checks pass, enable listening through
the public control API:

```bash
docker compose exec -T symphony bin/symphony rpc \
  'SymphonyElixir.Orchestrator.start_listening() |> IO.inspect()'
```

Use `start_refine_only_listening/0` instead when only refinement work should run. Do not invoke a
GenServer callback directly or use OTP `:sys` state functions for recovery; those are internal and
debugging interfaces, not supported operational controls. Monitor logs and confirm a new
persistence write is visible after restart.

Rollback is bounded but not zero-downtime: stop the PostgreSQL release before further writes,
retain its database/dump for diagnosis, restore the untouched pre-cutover SQLite database, and
start the retained SQLite-capable application artifact with its prior configuration. The new
release cannot use SQLite. Never attempt to merge writes made independently on both sides.

## Persistence and Restart Verification

Create or identify a harmless durable Settings change, then recreate only containers:

```bash
docker compose up -d --force-recreate
docker compose ps
curl --fail http://127.0.0.1:${SYMPHONY_DASHBOARD_PORT:-4000}/health/ready
```

Confirm the Settings change, PostgreSQL table counts, logs, and workspace marker still exist.
Exercise restart policies separately:

```bash
docker compose exec -T symphony sh -lc 'kill -KILL 1'
docker compose ps
docker compose exec -T postgres sh -lc 'kill -KILL 1'
docker compose ps
```

Both long-running services use `unless-stopped`; wait for health to recover and confirm the same
database state remains. A normal Symphony restart must not produce SQLite lock errors because no
SQLite runtime writer exists.

## Local CLI Development

Compose is not required for ordinary code/test work. Point the local CLI at any reachable
PostgreSQL database:

```bash
export DATABASE_URL='postgresql://symphony:password@127.0.0.1:5432/symphony_dev'
export SYMPHONY_DATABASE_POOL_SIZE=5
mise exec -- mix setup
mise exec -- mix symphony.migrate
mise exec -- mix build
mise exec -- ./bin/symphony --port 4000 --logs-root ./log
```

Plain `mix test` and `make all` remain database-free. Use the isolated `make pg-smoke` target only
with a fresh empty PostgreSQL smoke database. No launchd deployment machinery is maintained.
