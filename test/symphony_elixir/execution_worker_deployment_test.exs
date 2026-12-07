defmodule SymphonyElixir.ExecutionWorkerDeploymentTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Codex.ModelCatalog

  @compose Path.expand("../../compose.yaml", __DIR__)
  @host_override Path.expand("../../compose.host-override.yaml", __DIR__)
  @host_probe_sources [
                        Path.expand("../../lib/symphony_elixir/execution_requirement.ex", __DIR__),
                        Path.expand("../../lib/symphony_elixir/persistence/worker_registry.ex", __DIR__),
                        Path.expand("../../lib/symphony_elixir_web/controllers/worker_api_controller.ex", __DIR__)
                      ] ++ Path.wildcard(Path.expand("../../lib/symphony_elixir/host_probe/*.ex", __DIR__))
  @dockerfile Path.expand("../../Dockerfile", __DIR__)
  @live_e2e_dockerfile Path.expand("../support/live_e2e_docker/Dockerfile", __DIR__)
  @live_e2e_compose Path.expand("../support/live_e2e_docker/docker-compose.yml", __DIR__)
  @live_e2e_test Path.expand("live_e2e_test.exs", __DIR__)
  @mise Path.expand("../../mise.toml", __DIR__)
  @publish_workflow Path.expand("../../.github/workflows/publish-image.yml", __DIR__)
  @published_compose Path.expand("../../compose.worker-release.yaml", __DIR__)
  @quality_workflow Path.expand("../../.github/workflows/make-all.yml", __DIR__)

  test "shared Codex stage installs the checksum-verified standalone binary" do
    dockerfile = File.read!(@dockerfile)
    [_, codex_version] = Regex.run(~r/^ARG CODEX_VERSION=(\S+)$/m, dockerfile)

    assert codex_version == "0.174.0"
    assert "codex-cli #{codex_version}" == ModelCatalog.source_evidence().codex_version

    assert dockerfile =~
             "ARG CODEX_AMD64_SHA256=f724403204e9c42ce4d4f7d4a3de15b1d7aadb267cd0dd86e1f8d6e6da54aca1"

    assert dockerfile =~
             "ARG CODEX_ARM64_SHA256=0e9d1672dababe7ff0acdb78126d44faefaba7481805e7f1adad6f96e371275f"

    assert dockerfile =~ "ARG CODEX_CODE_MODE_AMD64_SHA256=9cdd310f36f72e7cab61856a9e21820512235bd41923eab1f86cf73623d11e74"

    assert dockerfile =~ "ARG CODEX_CODE_MODE_ARM64_SHA256=3aa036ef5704bd69b6a879a2cd660269fb34419423773fbbe0fe491109b25198"

    assert dockerfile =~ "amd64) codex_target=x86_64-unknown-linux-musl"
    assert dockerfile =~ "arm64) codex_target=aarch64-unknown-linux-musl"
    assert dockerfile =~ ~s(echo "unsupported Codex TARGETARCH: $TARGETARCH" >&2; exit 1)

    assert dockerfile =~
             ~s(https://github.com/openai/codex/releases/download/rust-v${CODEX_VERSION}/${codex_archive})

    assert dockerfile =~ "sha256sum --check --strict"
    assert dockerfile =~ ~s(install -m 755 "/tmp/codex-${codex_target}" /usr/local/bin/codex)
    assert dockerfile =~ "FROM toolchain AS worker"
    assert dockerfile =~ "ARG SYMPHONY_EMBED_CODEX=true"
    assert dockerfile =~ "FROM toolchain AS symphony-base"
    assert dockerfile =~ "FROM symphony-${SYMPHONY_EMBED_CODEX} AS symphony"
    assert length(Regex.scan(~r/COPY --from=codex \/usr\/local\/bin\/codex /, dockerfile)) == 3

    codex_stage = stage_body(dockerfile, "codex")
    checksum_offset = :binary.match(codex_stage, "sha256sum --check --strict") |> elem(0)
    extraction_offset = :binary.match(codex_stage, "tar --extract --gzip") |> elem(0)
    assert checksum_offset < extraction_offset
  end

  test "Codex runtime verifies the host archive before extraction and installs it in each capable target" do
    dockerfile = File.read!(@dockerfile)

    for source <- [stage_body(dockerfile, "codex"), File.read!(@live_e2e_dockerfile)] do
      for architecture <- ["AMD64", "ARM64"] do
        assert source =~ "ARG CODEX_CODE_MODE_#{architecture}_SHA256"
        assert source =~ ~s(codex_code_mode_sha256="$CODEX_CODE_MODE_#{architecture}_SHA256")
      end

      assert source =~ ~s(codex_code_mode_archive="codex-code-mode-host-${codex_target}.tar.gz")
      assert source =~ ~s(https://github.com/openai/codex/releases/download/rust-v${CODEX_VERSION}/${codex_code_mode_archive})
      assert source =~ ~s(install -m 755 "/tmp/codex-code-mode-host-${codex_target}" /usr/local/bin/codex-code-mode-host)
      [_, host_installation] = String.split(source, ~s(&& codex_code_mode_archive=), parts: 2)
      assert host_installation =~ ~s("$codex_code_mode_sha256" "/tmp/${codex_code_mode_archive}" | sha256sum --check --strict)
      checksum_offset = :binary.match(host_installation, "sha256sum --check --strict") |> elem(0)
      extraction_offset = :binary.match(host_installation, ~s(tar --extract --gzip --file "/tmp/${codex_code_mode_archive}")) |> elem(0)
      assert checksum_offset < extraction_offset
    end

    for target <- ["worker", "symphony-true", "execution-worker"] do
      assert stage_body(dockerfile, target) =~ "COPY --from=codex /usr/local/bin/codex-code-mode-host /usr/local/bin/codex-code-mode-host"
    end
  end

  test "Panel target selects Codex ownership at build time" do
    dockerfile = File.read!(@dockerfile)
    base = stage_body(dockerfile, "symphony-base")
    without_codex = stage_body(dockerfile, "symphony-false")
    with_codex = stage_body(dockerfile, "symphony-true")

    assert with_codex =~ "ENV CODEX_HOME=/home/symphony/.codex"
    assert with_codex =~ "COPY --from=codex /usr/local/bin/codex /usr/local/bin/codex"
    assert with_codex =~ ~s(VOLUME ["/home/symphony/.codex"])
    assert String.contains?(base, "CODEX_HOME") == false
    assert String.contains?(base, "/home/symphony/.codex") == false
    assert String.contains?(base, "COPY --from=codex") == false
    assert String.contains?(without_codex, "CODEX_HOME") == false
    assert String.contains?(without_codex, "COPY --from=codex") == false
  end

  test "live E2E worker receives the root Codex version and checksum pins" do
    dockerfile = File.read!(@dockerfile)
    live_dockerfile = File.read!(@live_e2e_dockerfile)
    live_compose = File.read!(@live_e2e_compose)
    live_test = File.read!(@live_e2e_test)

    assert length(Regex.scan(~r/^ARG CODEX_VERSION=/m, dockerfile <> live_dockerfile)) == 1

    for argument <- ["CODEX_VERSION", "CODEX_AMD64_SHA256", "CODEX_ARM64_SHA256", "CODEX_CODE_MODE_AMD64_SHA256", "CODEX_CODE_MODE_ARM64_SHA256"] do
      assert live_dockerfile =~ ~r/^ARG #{argument}$/m
      assert length(Regex.scan(~r/^        #{argument}: \$\{SYMPHONY_LIVE_#{argument}:\?\}$/m, live_compose)) == 2
      assert live_test =~ ~s|Map.fetch!(codex_build_args, "#{argument}")|
    end

    assert live_dockerfile =~ "amd64) codex_target=x86_64-unknown-linux-musl"
    assert live_dockerfile =~ "arm64) codex_target=aarch64-unknown-linux-musl"
    assert live_dockerfile =~ "sha256sum --check --strict"
    assert live_dockerfile =~ ~s(install -m 755 "/tmp/codex-${codex_target}" /usr/local/bin/codex)

    forbidden_installation =
      ~r/npm install.*@openai\/codex|codex\.js|\/usr\/local\/bin\/node|npm-cli\.js|npx-cli\.js|\/usr\/local\/lib\/node_modules/

    assert Regex.match?(forbidden_installation, dockerfile <> live_dockerfile) == false
  end

  test "all Codex targets inherit one pinned mise-managed Elixir toolchain" do
    dockerfile = File.read!(@dockerfile)
    mise = File.read!(@mise)

    assert dockerfile =~ "ARG ELIXIR_IMAGE=elixir:1.19.5-otp-28-slim"
    assert dockerfile =~ "ARG MISE_VERSION=2025.8.16"
    assert dockerfile =~ "FROM ${ELIXIR_IMAGE} AS toolchain"

    assert dockerfile =~
             ~s("https://github.com/jdx/mise/releases/download/v${MISE_VERSION}/mise-v${MISE_VERSION}-linux-${mise_arch}.tar.gz")

    assert dockerfile =~
             "tar --extract --gzip --directory /usr/local/bin --strip-components=2 mise/bin/mise"

    assert dockerfile =~ "mise link erlang@28 /usr/local"
    assert dockerfile =~ "mise link elixir@1.19.5-otp-28 /usr/local"
    assert mise =~ ~s(erlang = "28.5")
    assert mise =~ ~s(elixir = "1.19.5-otp-28")

    for stage <- ["worker", "symphony-base", "execution-worker"] do
      assert dockerfile =~ "FROM toolchain AS #{stage}"
      body = stage_body(dockerfile, stage)
      assert body =~ "MIX_HOME="
      assert body =~ "HEX_HOME="
      assert body =~ "MISE_CACHE_DIR="
      assert body =~ "XDG_CACHE_HOME="
    end
  end

  test "publication CI statically owns non-root read-only toolchain smoke" do
    workflow = File.read!(@publish_workflow)
    compose = File.read!(@compose)

    for target <- ["symphony", "worker", "execution-worker"] do
      assert workflow =~ "--target #{target}"
      assert workflow =~ "symphony-toolchain:#{target}"
    end

    assert workflow =~ "command -v mise"
    assert workflow =~ "command -v mix"
    assert workflow =~ "command -v elixir"
    assert workflow =~ "command -v erl"
    assert workflow =~ "command -v make"
    assert length(Regex.scan(~r/command -v gh/, workflow)) == 4

    assert length(
             Regex.scan(
               ~r/git config --system --get-all credential\.https:\/\/github\.com\.helper/,
               workflow
             )
           ) == 3

    assert length(
             Regex.scan(
               ~r/git config --system --get-all url\.https:\/\/github\.com\/\.insteadOf/,
               workflow
             )
           ) == 3

    # docs/spec-reliability-security.md redaction boundary: prevent secret disclosure.
    refute workflow =~ "git credential fill"
    assert workflow =~ "--read-only"
    assert workflow =~ "--user 10002:10002"
    assert workflow =~ "--tmpfs /tmp:rw,exec,mode=1777"
    assert workflow =~ "--tmpfs /worker/cache:rw,exec,mode=1777"
    assert workflow =~ "--tmpfs /worker/workspaces:rw,exec,mode=1777"
    assert workflow =~ "mise exec -- mix --version"
    assert length(Regex.scan(~r/! command -v node && ! command -v npm && ! command -v npx/, workflow)) == 8
    assert length(Regex.scan(~r/&& command -v codex && command -v codex-code-mode-host &&/, workflow)) == 5
    assert length(Regex.scan(~r/codex app-server --help/, workflow)) == 5
    assert length(Regex.scan(~r/codex --version/, workflow)) == 5
    assert workflow =~ "mix format --check-formatted"
    assert workflow =~ "Formatting: drift detected"
    assert workflow =~ "needs: [quality-gate, publish]"
    assert workflow =~ "if: always()"
    assert length(Regex.scan(~r/^      - \/tmp:exec,mode=1777$/m, compose)) == 2
  end

  test "blocking quality workflow owns repository aggregate" do
    quality = File.read!(@quality_workflow)
    assert quality =~ "scripts/quality.sh"
  end

  test "all Codex images configure token-free GitHub credentials at system scope" do
    dockerfile = File.read!(@dockerfile)
    compose = File.read!(@compose)

    for stage <- ["worker", "symphony-base", "execution-worker"] do
      body = stage_body(dockerfile, stage)

      assert body =~ ~r/^\s*gh \\?$/m, "#{stage} must install gh"

      assert body =~
               "git config --system credential.https://github.com.helper '!gh auth git-credential'"

      assert body =~
               "git config --system url.https://github.com/.insteadOf 'git@github.com:'"

      # docs/spec-reliability-security.md redaction boundary: prevent secret disclosure.
      refute body =~ "x-access-token"
      # docs/spec-reliability-security.md redaction boundary: prevent secret disclosure.
      refute body =~ ~r/git config.*\$(?:GH_TOKEN|GITHUB_TOKEN)/
    end

    # docs/compose.md security boundary: Compose must not inject credential material.
    refute compose =~ ~r/GIT_CONFIG_(?:GLOBAL|COUNT|KEY|VALUE)/
  end

  test "trusted HTTP worker is opt-in, isolated, and non-privileged" do
    compose = File.read!(@compose)
    worker = compose |> String.split("  execution-worker:\n", parts: 2) |> List.last()
    worker = worker |> String.split("\nvolumes:\n", parts: 2) |> List.first()

    assert worker =~ ~s(profiles: ["execution-worker"])
    assert worker =~ "target: execution-worker"
    assert worker =~ "SYMPHONY_ROLE: worker"
    assert worker =~ "SYMPHONY_PANEL_URL: http://symphony:4000"
    assert worker =~ "SYMPHONY_WORKER_TOKEN: ${SYMPHONY_WORKER_REGISTRATION_TOKEN:-}"
    assert worker =~ "read_only: true"
    assert worker =~ "no-new-privileges:true"
    assert worker =~ "cap_drop:\n      - ALL"
    assert worker =~ "execution_worker_workspaces:/worker/workspaces"
    assert worker =~ "execution_worker_cache:/worker/cache"
    assert worker =~ "execution_worker_logs:/worker/logs"
    assert worker =~ "- worker_control\n      - worker_egress"
    # docs/compose.md security boundary: prevent database/control-plane access.
    refute worker =~ "DATABASE_URL"
    # docs/compose.md security boundary: prevent database/control-plane access.
    refute worker =~ "POSTGRES_"
    assert worker =~ "LINEAR_API_KEY"
    # docs/compose.md security boundary: the execution worker cannot join the database network.
    refute worker =~ "- database"
  end

  test "Compose application services have no container control plane" do
    compose = File.read!(@compose)

    for service <- ["migrate", "symphony", "execution-worker"] do
      body = service_body(compose, service)

      assert body =~ "read_only: true", "#{service} must keep a read-only filesystem"
      assert body =~ "no-new-privileges:true", "#{service} must keep no-new-privileges"
      assert body =~ "cap_drop:\n      - ALL", "#{service} must drop all capabilities"
      # docs/compose.md security boundary: prevent database/control-plane access.
      refute body =~ ~r/^\s*privileged:\s*true\s*$/m
      # docs/compose.md security boundary: prevent database/control-plane access.
      refute body =~ "/var/run/docker.sock"
      # docs/compose.md security boundary: prevent database/control-plane access.
      refute body =~ "/run/docker.sock"
      # docs/compose.md security boundary: prevent database/control-plane access.
      refute body =~ ~r/(?:podman|containerd|nerdctl).*\.sock/i
    end
  end

  test "Panel and execution worker runtime stages do not install container-engine CLIs" do
    dockerfile = File.read!(@dockerfile)

    for stage <- ["toolchain", "worker", "symphony", "execution-worker"] do
      body = stage_body(dockerfile, stage)

      # docs/compose.md security boundary: application images have no container control plane.
      refute body =~ ~r/^\s*(?:docker(?:-\S+)?|buildx|podman(?:-\S+)?|nerdctl)\s*\\?\s*$/mi
      refute body =~ ~r/^\s*(?:COPY|ADD)\s+.*(?:docker|buildx|podman|nerdctl)/mi
    end
  end

  test "host-probe control-plane support adds no service or container control plane" do
    compose = File.read!(@compose) <> File.read!(@host_override)
    probe_source = Enum.map_join(@host_probe_sources, "\n", &File.read!/1)

    assert String.contains?(compose, "host-probe:") == false
    assert String.contains?(compose, "HOST_PROBE_") == false
    assert Regex.match?(~r/System\.cmd\(\s*\"(?:docker|podman|nerdctl|buildx)\"/, probe_source) == false
    assert String.contains?(probe_source, "docker.sock") == false
    assert String.contains?(probe_source, "containerd.sock") == false
  end

  test "image and source identity are required and example values are exact" do
    compose = File.read!(@compose)
    env = File.read!(Path.expand("../../.env.example", __DIR__))

    assert compose =~ ~r/SYMPHONY_EXECUTION_WORKER_IMAGE:-\S+:[0-9a-f]{40}/
    assert compose =~ ~r/SYMPHONY_EXECUTION_WORKER_SOURCE_REVISION:-[0-9a-f]{40}/
    assert env =~ ~r/SYMPHONY_IMAGE=\S+\n/
    assert env =~ ~r/SYMPHONY_EXECUTION_WORKER_IMAGE=\S+:[0-9a-f]{40}\n/
    assert env =~ ~r/SYMPHONY_EXECUTION_WORKER_SOURCE_REVISION=[0-9a-f]{40}\n/
  end

  test "publication workflow publishes only immutable Panel and execution worker tags" do
    workflow = File.read!(@publish_workflow)

    assert workflow =~ "WORKER_IMAGE: ghcr.io/vikingmew/symphony-execution-worker"
    assert workflow =~ "target: execution-worker"
    assert workflow =~ "platforms: linux/amd64,linux/arm64"
    assert workflow =~ "worker_tags=\"${WORKER_IMAGE}:sha-${GITHUB_SHA}\""
    assert workflow =~ "tags=\"${IMAGE}:sha-${GITHUB_SHA}\""
    assert workflow =~ "worker_release_tag=\"${WORKER_IMAGE}:${GITHUB_REF_NAME}\""
    assert workflow =~ "release_tag=\"${IMAGE}:${GITHUB_REF_NAME}\""
    # docs/compose.md supply-chain boundary: deployment images use immutable tags.
    refute workflow =~ ~S("${IMAGE}:latest")
    refute workflow =~ ~S("${WORKER_IMAGE}:latest")
    refute workflow =~ "tags+=\", latest\""
    assert workflow =~ "Inspect worker manifest platforms"
    assert workflow =~ "Smoke published worker on both platforms"
  end

  test "published Compose validation includes both Codex worker mounts" do
    workflow = File.read!(@publish_workflow)

    assert workflow =~
             "docker compose -f compose.yaml -f compose.worker-release.yaml -f compose.host-override.yaml --profile execution-worker config --format json"

    assert workflow =~ ~r/\.services\["execution-worker"\]\.image == env\.SYMPHONY_EXECUTION_WORKER_IMAGE/
    assert workflow =~ ~r/\.services\["execution-worker"\] \| has\("build"\)/
    refute workflow =~ "pull_policy"
    assert workflow =~ ~r/\.services\["execution-worker"\]\.profiles == \["execution-worker"\]/
    assert workflow =~ ~s(.type == "volume" and .target == "/home/symphony/.codex")
    assert workflow =~ ~s(.source == env.SYMPHONY_EXECUTION_WORKER_CODEX_AUTH_FILE)
    assert workflow =~ ~s(.target == "/home/symphony/.codex/auth.json")
    # Compose v2.x (the CI runner ships 2.38.2) does not render
    # `bind.create_host_path` in `docker compose config` output, which made the
    # workflow clause asserting on it always false. The host-bind contract is
    # pinned by the source/target clauses above instead.
    refute workflow =~ ~s(.bind.create_host_path)
  end

  test "published Compose removes the worker build and requires its image" do
    compose = File.read!(@published_compose)
    worker = service_body(compose, "execution-worker")

    assert worker =~ "build: !reset null"
    assert worker =~ "SYMPHONY_EXECUTION_WORKER_IMAGE:?set SYMPHONY_EXECUTION_WORKER_IMAGE"
    refute worker =~ "pull_policy"
  end

  test "published migration and Panel require the same immutable image" do
    compose = File.read!(@published_compose)
    local_compose = File.read!(@compose)
    required_image = "${SYMPHONY_IMAGE:?set SYMPHONY_IMAGE to an immutable ghcr.io/vikingmew/symphony tag or digest}"

    for service <- ["migrate", "symphony"] do
      body = service_body(compose, service)
      assert body =~ "build: !reset null"
      assert body =~ "image: #{required_image}"
      refute body =~ "pull_policy"
    end

    # docs/compose.md supply-chain boundary: published Compose uses an immutable image reference.
    refute compose =~ ":latest"
    assert local_compose =~ "image: ${SYMPHONY_IMAGE:-symphony:local}"
    assert local_compose =~ "build:"
  end

  test "published deployment and rollback commands always use all three files" do
    readme = File.read!(Path.expand("../../README.md", __DIR__))
    compose_guide = File.read!(Path.expand("../../docs/compose.md", __DIR__))
    worker_guide = File.read!(Path.expand("../../docs/execution-worker-operations.md", __DIR__))

    readme_commands = command_lines_between(readme, "For a published deployment", "The final image")
    guide_commands = command_lines_between(compose_guide, "## Published Multi-architecture Image", "## Daily Operations")

    rollback_commands =
      command_lines_between(compose_guide, "For a published-image deployment", "To roll application code back")

    worker_commands =
      command_lines_between(worker_guide, "For a published deployment", "Start the Panel") ++
        command_lines_between(worker_guide, "For a published rollback", "Verify the worker")

    for command <- readme_commands ++ guide_commands ++ rollback_commands ++ worker_commands do
      if command =~ "scripts/deploy.sh" do
        assert command =~ "scripts/deploy.sh deploy ", command
      else
        if command =~ "-f compose.yaml" do
          assert command =~ "-f compose.yaml -f compose.host-override.yaml", command
        end
      end
    end
  end

  test "published worker Panel excludes Codex from its image and volumes" do
    workflow = File.read!(@publish_workflow)
    compose = File.read!(@published_compose)
    panel = service_body(compose, "symphony")

    assert workflow =~ "target: symphony\n          build-args: SYMPHONY_EMBED_CODEX=false"

    assert workflow =~
             "docker build --target symphony --build-arg SYMPHONY_EMBED_CODEX=false"

    assert workflow =~ "! command -v node && ! command -v npm && ! command -v npx && ! command -v codex"
    assert panel =~ "SYMPHONY_EXECUTION_MODE: worker"
    assert panel =~ "volumes: !override"
    assert panel =~ "gh_config:/home/symphony/.config/gh"
  end

  test "execution worker keeps its Codex directory volume and binds the host auth file" do
    dockerfile = File.read!(@dockerfile)
    compose = File.read!(@compose)
    override = File.read!(@host_override)
    worker_image = stage_body(dockerfile, "execution-worker")
    worker_service = service_body(compose, "execution-worker")
    override_model = YamlElixir.read_from_file!(@host_override)

    assert worker_image =~ "CODEX_HOME=/home/symphony/.codex"
    assert worker_image =~ "COPY --from=codex /usr/local/bin/codex /usr/local/bin/codex"
    assert worker_service =~ "execution_worker_codex:/home/symphony/.codex"

    assert override_model == %{
             "services" => %{
               "execution-worker" => %{
                 "volumes" => [
                   %{
                     "type" => "bind",
                     "source" => "${SYMPHONY_EXECUTION_WORKER_CODEX_AUTH_FILE:?set SYMPHONY_EXECUTION_WORKER_CODEX_AUTH_FILE to the host Codex auth.json file}",
                     "target" => "/home/symphony/.codex/auth.json",
                     "bind" => %{"create_host_path" => false}
                   }
                 ]
               }
             }
           }

    refute override =~ ~r/^\s*source:\s*\/(?:home|Users|var|tmp)\//m
    refute override =~ ~r/(?:access_token|refresh_token|sk-[A-Za-z0-9]|eyJ[A-Za-z0-9_-]+)/i
  end

  defp service_body(compose, service) do
    compose
    |> String.split("  #{service}:\n", parts: 2)
    |> List.last()
    |> String.split(~r/^  [a-zA-Z0-9_-]+:\n/m, parts: 2)
    |> List.first()
  end

  defp command_lines_between(document, from, to) do
    document
    |> String.split(from, parts: 2)
    |> List.last()
    |> String.split(to, parts: 2)
    |> List.first()
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "docker compose "))
  end

  defp stage_body(dockerfile, stage) do
    dockerfile
    |> String.split(~r/^FROM .* AS #{Regex.escape(stage)}\s*$/m, parts: 2)
    |> List.last()
    |> String.split(~r/^FROM /m, parts: 2)
    |> List.first()
  end
end
