defmodule SymphonyElixir.Worker.Executor do
  @moduledoc "Lease-owned preparation, execution, validation, and handoff pipeline."

  alias SymphonyElixir.Codex.{AppServer, DynamicTool}
  alias SymphonyElixir.Config, as: RuntimeConfig
  alias SymphonyElixir.Config.RuntimeResolver
  alias SymphonyElixir.GitHub.PullRequest
  alias SymphonyElixir.Linear.{Client, Issue}

  alias SymphonyElixir.Worker.{
    Command,
    Config,
    Executor.DeliveryEvidence,
    LinearToolAuditRecorder,
    Paths,
    Payload,
    Validation
  }

  alias SymphonyElixir.WorkerResult

  @linear_endpoint "https://api.linear.app/graphql"
  @codex_shutdown_grace_ms 5_000

  use SymphonyElixir.Worker.Executor.Sections.PreparedExecution

  @spec execute(Config.t(), map()) :: map()
  def execute(config, claim), do: execute(config, claim, fn _phase, _payload -> :ok end)

  @spec execute(Config.t(), map(), (String.t(), map() -> term())) :: map()
  def execute(config, claim, progress) do
    execute_with_delivery(config, claim, progress, &run_codex/5, &handoff/4)
  end

  @doc false
  @spec execute_with_delivery(Config.t(), map(), function(), function(), function()) :: map()
  def execute_with_delivery(config, claim, progress, launch, deliver) do
    Process.flag(:trap_exit, true)

    with {:ok, payload} <- Payload.parse(claim["execution"]),
         {:ok, workspace} <- Paths.lease_dir(config, claim["project_id"], claim["task_id"], claim["lease_id"]),
         {:ok, log_dir} <- Paths.log_dir(config, claim["task_id"], claim["lease_id"]),
         :ok <- File.mkdir_p(workspace),
         :ok <- not_cancelled(),
         {:ok, source} <- prepare(payload, workspace, progress),
         :ok <- run_steps(payload.hooks, workspace, :hook_failed),
         :ok <- not_cancelled(),
         %{status: :passed} = codex <- launch.(config, claim, recovery_prompt(payload, source), workspace, progress),
         {:ok, handoff_requirement} <- handoff_requirement(payload, codex, workspace),
         {:ok, validation} <-
           validate_handoff_requirement(handoff_requirement, config, claim, source, codex, payload.gates, workspace, log_dir),
         :ok <- not_cancelled(),
         {:ok, handoff} <- deliver.(config, claim, payload, codex) do
      summary = summary(config, claim, source, codex, validation)
      Validation.write!(Path.join(log_dir, "validation.json"), summary)
      Map.merge(summary, %{status: :completed, phase: :handoff, handoff: handoff})
    else
      result -> DeliveryEvidence.recovery_outcome(execution_result(result), get_in(claim, ["execution", "handoff", "recovery"]))
    end
  end

  defp recovery_prompt(payload, %{conflict_paths: paths}) do
    instructions = payload.handoff["recovery"]["instructions"]
    update_in(payload.codex.prompt, &(&1 <> "\n\n#{instructions}\nLocal conflict paths: #{Jason.encode!(paths)}"))
  end

  defp recovery_prompt(payload, _source), do: payload

  defp conflict_paths(base, timeout, workspace, progress) do
    operation = "git_merge_tree"
    command = "git merge-tree --write-tree --no-messages --name-only -z HEAD #{shell(base)}"

    case run_source_command(operation, command, timeout, workspace, progress) do
      %{exit_code: code, detail: output} when code in [0, 1] ->
        complete_source_progress(progress, operation, "Conflict paths identified")
        [_tree | paths] = String.split(output, <<0>>, trim: true)
        {:ok, paths}

      other ->
        source_query_error(operation, "checkout_failed", :merge_tree_failed, other, progress)
    end
  end

  defp execution_result(:cancelled), do: cancelled_result()

  defp execution_result({:validation_cancelled, summary}),
    do: Map.merge(summary, Map.merge(cancelled_result(), %{phase: :validation}))

  defp execution_result({:validation_failed, summary}),
    do: Map.merge(summary, %{status: :failed, phase: :validation})

  defp execution_result({:blocked, :source_topology_invalid, evidence}) do
    %{status: :blocked, reason: :source_topology_invalid, detail: evidence.detail, failure_evidence: evidence}
  end

  defp execution_result({:blocked, reason, detail}),
    do: %{status: :blocked, reason: reason, detail: detail}

  defp execution_result({:blocked, reason, detail, validation}),
    do: %{status: :blocked, reason: reason, detail: detail, validation: validation}

  defp execution_result({:error, :source_preparation_timeout, evidence}) do
    %{
      status: :failed,
      reason: :source_preparation_timeout,
      detail: evidence.output,
      failure_evidence: evidence
    }
  end

  defp execution_result({:error, reason, detail}), do: execution_failure(reason, detail)
  defp execution_result({:error, reason}), do: execution_failure(reason, nil)

  defp execution_result(%{status: :failed, reason: reason, detail: detail}),
    do: %{status: :failed, reason: reason, detail: detail}

  defp execution_result(%{status: :cancelled} = result),
    do: Map.put(cancelled_result(), :detail, result.detail)

  defp execution_result(%{status: status} = result),
    do: %{status: :failed, reason: status, detail: result.detail}

  defp execution_result(status) when status in [:failed, :timed_out, :cancelled, :toolchain_unavailable],
    do: %{status: :failed, reason: status}

  defp run_codex(config, claim, payload, workspace, progress) do
    codex = payload.codex
    started = System.monotonic_time(:millisecond)
    proof_secret = :crypto.strong_rand_bytes(32)

    execution_result =
      run_cancellable_codex(fn session_observer ->
        RuntimeConfig.with_workflow_context(codex_workflow(config, codex, payload), fn ->
          issue = %Issue{
            id: Map.fetch!(claim, "issue_id"),
            identifier: codex.issue.identifier,
            title: codex.issue.title,
            description: codex.issue.description,
            branch_name: payload.branch,
            url: Map.get(payload.handoff, "issue_url")
          }

          progress.("codex_starting", %{})

          audit_key = {:worker_delivery_audit, make_ref()}
          Process.put(audit_key, [])
          audit_recorder = recording_audit_recorder(config, claim, audit_key)

          project = RuntimeConfig.settings!().project

          app_server_opts = [
            profile: codex.profile,
            run_id: Map.fetch!(claim, "run_id"),
            bounded_startup_context: Map.get(config, :probe_id) == "local-host",
            on_message: &forward_codex_progress(&1, progress),
            dynamic_tool_opts: [
              allowed_updates: Map.get(payload.handoff, "allowed_updates", %{}),
              audit_recorder: audit_recorder,
              task_id: Map.fetch!(claim, "task_id"),
              graphql: &worker_graphql/2,
              pull_request_proof_secret: proof_secret,
              pull_request_creator: project_pull_request_creator(project, payload.handoff["recovery"]["url"])
            ]
          ]

          result = run_app_server(workspace, codex.prompt, issue, app_server_opts, session_observer)
          {result, completion_evidence(codex.profile, Process.delete(audit_key))}
        end)
      end)

    codex_result(execution_result, proof_secret, started)
  end

  defp codex_result(execution_result, proof_secret, started) do
    {result, delivery_evidence} =
      case execution_result do
        {result, delivery_evidence} -> {result, delivery_evidence}
        :cancelled -> {:cancelled, nil}
      end

    duration_ms = System.monotonic_time(:millisecond) - started

    case result do
      :cancelled ->
        %{status: :cancelled, duration_ms: duration_ms, detail: "cancelled during codex app-server run"}

      {:ok, app_server_result} ->
        %{
          status: :passed,
          session_id: Map.fetch!(app_server_result, :session_id),
          handoff: Map.get(app_server_result, :handoff),
          delivery_evidence: delivery_evidence,
          proof_secret: proof_secret,
          duration_ms: duration_ms
        }

      {:error, {reason, detail}} when reason in [:codex_upstream_capacity, :codex_turn_failed] ->
        %{status: :failed, reason: reason, duration_ms: duration_ms, detail: detail}

      {:error, reason} ->
        %{status: :failed, reason: codex_failure_reason(reason), duration_ms: duration_ms, detail: inspect(reason)}
    end
  end

  defp project_pull_request_creator(project, recovery_url) do
    fn issue, rendered, _opts -> PullRequest.ensure_open(issue, project, rendered, recovery_url: recovery_url) end
  end

  defp run_app_server(workspace, prompt, issue, opts, session_observer) do
    with {:ok, session} <- AppServer.start_session(workspace, opts) do
      session_observer.(session)

      try do
        AppServer.run_turn(session, prompt, issue, opts)
      after
        AppServer.stop_session(session)
      end
    end
  end

  defp run_cancellable_codex(fun) do
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)

        result =
          fun.(fn session ->
            send(parent, {:codex_app_server_session, self(), session})
          end)

        send(parent, {:codex_app_server_result, self(), result})
      end)

    await_cancellable_codex(pid, ref, nil)
  end

  defp await_cancellable_codex(pid, ref, session) do
    receive do
      {:codex_app_server_session, ^pid, session} ->
        await_cancellable_codex(pid, ref, session)

      {:codex_app_server_result, ^pid, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:error, {:codex_app_server_process_down, reason}}

      {:EXIT, from, :shutdown} when is_pid(from) ->
        Process.put(:worker_cancelled, true)
        stop_app_server(session)
        Process.exit(pid, :shutdown)
        await_codex_shutdown(pid, ref)
    end
  end

  defp stop_app_server(nil), do: :ok
  defp stop_app_server(session), do: AppServer.stop_session(session)

  defp await_codex_shutdown(pid, ref) do
    receive do
      {:codex_app_server_result, ^pid, _result} ->
        Process.demonitor(ref, [:flush])
        :cancelled

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        :cancelled
    after
      @codex_shutdown_grace_ms ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, _reason} -> :cancelled
        end
    end
  end

  defp codex_failure_reason({:execution_capability_unavailable, _detail}), do: :execution_capability_unavailable
  defp codex_failure_reason(:execution_capability_unavailable), do: :execution_capability_unavailable
  defp codex_failure_reason(_reason), do: :failed

  defp completion_evidence(profile, events), do: DeliveryEvidence.completion(profile, events)

  defp forward_codex_progress(%{event: :session_started, session_id: session_id} = message, progress) do
    progress.("codex_session_started", %{session_id: session_id, codex: message})
  end

  defp forward_codex_progress(%{event: _event} = message, progress) do
    progress.("codex_update", %{codex: message})
  end

  @doc false
  @spec codex_workflow(Config.t(), map(), Payload.t()) :: map()
  def codex_workflow(config, codex, payload) do
    %{
      config: %{
        "workspace" => %{"root" => config.workspace_root},
        "codex" => codex.config,
        "project" => %{"repository_url" => payload.repository, "default_branch" => payload.default_branch}
      },
      prompt: "",
      prompt_template: ""
    }
  end

  @doc false
  @spec prepare(Payload.t(), Path.t(), (String.t(), map() -> term())) ::
          {:ok, map()} | {:blocked, atom(), map()} | {:error, term()} | {:error, term(), map()} | :cancelled | map()
  def prepare(payload, workspace, progress) do
    timeout = payload.initialize_timeout_seconds
    depth = payload.checkout_depth

    with :ok <- not_cancelled(),
         :ok <- recreate_workspace(workspace),
         :ok <-
           source_command(
             "clone_failed",
             "git_clone",
             "git clone --progress --depth #{depth} --branch #{shell(payload.default_branch)} --no-checkout -- #{shell(payload.repository)} .",
             timeout,
             workspace,
             progress,
             :clone_failed
           ),
         :ok <- not_cancelled(),
         :ok <-
           fetch_branch(payload.default_branch, depth, timeout, workspace, progress, :default_branch_fetch_failed) do
      prepare_source(payload, depth, timeout, workspace, progress)
    end
  end

  defp recreate_workspace(workspace) do
    with {:ok, _paths} <- File.rm_rf(workspace),
         :ok <- File.mkdir_p(workspace) do
      :ok
    else
      reason -> {:error, {:source_preparation_failed, :workspace_recreation_failed, reason}}
    end
  end

  defp fetch_branch(branch, depth, timeout, workspace, progress, failure) do
    refspec = "+refs/heads/#{branch}:refs/remotes/origin/#{branch}"

    source_command(
      "fetch_failed",
      "git_fetch",
      "git fetch --progress --no-tags --depth #{depth} origin #{shell(refspec)}",
      timeout,
      workspace,
      progress,
      failure
    )
  end

  defp prepare_task_branch(%{handoff: %{"recovery" => %{}}} = payload, base_sha, depth, timeout, workspace, progress) do
    with {:ok, task_sha} <- checkout_remote_task_head(payload.branch, depth, timeout, workspace, progress),
         :ok <- ensure_common_ancestor(payload.branch, payload.default_branch, base_sha, task_sha, depth, timeout, workspace, progress),
         {:ok, paths} <- conflict_paths(base_sha, timeout, workspace, progress) do
      {:ok, task_sha, %{conflict_paths: paths}}
    end
  end

  defp prepare_task_branch(payload, base_sha, depth, timeout, workspace, progress) do
    %{branch: branch, default_branch: default_branch} = payload
    default_ref = "refs/remotes/origin/#{default_branch}"

    with {:ok, task_sha} <-
           prepare_ordinary_branch({branch, default_branch, base_sha}, depth, timeout, workspace, progress),
         :ok <- verify_prepared_branch(default_ref, base_sha, task_sha, timeout, workspace, progress) do
      {:ok, task_sha, %{}}
    end
  end

  defp prepare_ordinary_branch({branch, default_branch, base_sha}, depth, timeout, workspace, progress) do
    lookup =
      run_source_command(
        "git_branch_lookup",
        "git ls-remote --exit-code --heads -- origin #{shell(branch)}",
        timeout,
        workspace,
        progress
      )

    case lookup do
      %{status: :passed} ->
        prepare_existing_task_branch(
          {branch, default_branch, base_sha},
          {depth, timeout, workspace, progress}
        )

      %{status: :failed, exit_code: 2} ->
        complete_source_progress(progress, "git_branch_lookup", "Remote task branch not found")

        source_command(
          "checkout_failed",
          "git_checkout",
          "git checkout -b #{shell(branch)} #{shell(base_sha)}",
          timeout,
          workspace,
          progress,
          :task_branch_create_failed
        )
        |> task_branch_created(base_sha)

      %{status: :cancelled} = result ->
        result

      %{status: :timed_out} = result ->
        failed_source_progress(progress, "git_branch_lookup", result.detail)
        source_timeout("fetch_failed", "git_branch_lookup", result)

      result ->
        failed_source_progress(progress, "git_branch_lookup", result.detail)
        {:error, {:source_preparation_failed, :task_branch_lookup_failed, result}}
    end
  end

  defp prepare_existing_task_branch({branch, default_branch, base_sha}, {depth, timeout, workspace, progress}) do
    complete_source_progress(progress, "git_branch_lookup", "Remote task branch found")

    with {:ok, task_sha} <- checkout_remote_task_head(branch, depth, timeout, workspace, progress),
         :ok <-
           sync_task_branch(
             {branch, default_branch, base_sha, task_sha},
             {depth, timeout, workspace, progress}
           ) do
      {:ok, task_sha}
    end
  end

  defp checkout_remote_task_head(branch, depth, timeout, workspace, progress) do
    with :ok <- fetch_branch(branch, depth, timeout, workspace, progress, :task_branch_fetch_failed),
         :ok <-
           source_command("checkout_failed", "git_checkout", "git checkout -b #{shell(branch)} #{shell("refs/remotes/origin/#{branch}")}", timeout, workspace, progress, :task_branch_checkout_failed) do
      resolve_commit("HEAD", timeout, workspace, progress, :task_head_resolution_failed)
    end
  end

  defp source_command(phase, operation, command, timeout, workspace, progress, failure) do
    result = run_source_command(operation, command, timeout, workspace, progress)

    case result do
      %{status: :passed} ->
        complete_source_progress(progress, operation, "#{operation} completed")
        :ok

      %{status: :cancelled} = cancelled ->
        failed_source_progress(progress, operation, cancelled.detail)
        cancelled

      %{status: :timed_out} = timed_out ->
        failed_source_progress(progress, operation, timed_out.detail)
        source_timeout(phase, operation, timed_out)

      failed ->
        failed_source_progress(progress, operation, failed.detail)
        {:error, {:source_preparation_failed, failure, failed}}
    end
  end

  defp run_source_command(operation, command, timeout, workspace, progress) do
    source_progress(progress, operation, "started", "#{operation} started")

    Command.run(%{command: command, timeout_seconds: timeout}, workspace, fn detail ->
      source_progress(progress, operation, "output", detail)
    end)
  end

  defp complete_source_progress(progress, operation, detail),
    do: source_progress(progress, operation, "completed", detail)

  defp failed_source_progress(progress, operation, detail),
    do: source_progress(progress, operation, "failed", detail)

  defp source_progress(progress, operation, status, detail) do
    progress.("source_preparation", %{
      source: "worker",
      operation: operation,
      status: status,
      detail: detail
    })
  end

  defp source_timeout(phase, operation, result) do
    output = if String.trim(result.detail) == "", do: "#{operation} timed out without command output", else: result.detail

    {:error, :source_preparation_timeout,
     %{
       phase: phase,
       command_status: "timed_out",
       operation: operation,
       duration_ms: result.duration_ms,
       output: output
     }}
  end

  defp resolve_commit(ref, timeout, workspace, progress, failure) do
    resolve_source_commit(ref, failure, timeout, workspace, progress)
    |> trim_source_value()
  end

  defp current_branch(workspace) do
    {timeout, workspace, progress} = workspace
    result = resolve_current_branch(timeout, workspace, progress)

    trim_source_value(result)
  end

  defp run_steps(steps, workspace, failure) do
    Enum.reduce_while(steps, :ok, fn step, :ok ->
      with :ok <- not_cancelled(),
           %{status: :passed} <- Command.run(step, workspace) do
        {:cont, :ok}
      else
        %{status: :cancelled} = result -> {:halt, result}
        :cancelled -> {:halt, %{status: :cancelled, detail: "cancelled before phase"}}
        result -> {:halt, {:error, {failure, result}}}
      end
    end)
  end

  defp run_gate(gate, workspace) do
    case not_cancelled() do
      :ok -> Command.run(gate, workspace)
      :cancelled -> %{status: :cancelled, exit_code: nil, duration_ms: 0, detail: "cancelled before gate"}
    end
  end

  defp validate(config, claim, source, codex, gates, workspace, log_dir) do
    validation = Validation.run(gates, workspace, &run_gate/2)
    summary = summary(config, claim, source, codex, validation)
    if log_dir, do: Validation.write!(Path.join(log_dir, "validation.json"), summary)

    case validation.overall_status do
      :passed -> {:ok, validation}
      :cancelled -> {:validation_cancelled, summary}
      _ -> {:validation_failed, summary}
    end
  end

  @doc false
  @spec handoff_requirement(Payload.t(), map(), Path.t()) :: DeliveryEvidence.handoff_check()
  defdelegate handoff_requirement(payload, codex, workspace), to: DeliveryEvidence

  defp validate_handoff_requirement(:ready, config, claim, source, codex, gates, workspace, log_dir) do
    validate(config, claim, source, codex, gates, workspace, log_dir)
  end

  defp validate_handoff_requirement(
         {:blocked, reason, detail},
         config,
         claim,
         source,
         codex,
         gates,
         workspace,
         log_dir
       ) do
    case validate(config, claim, source, codex, gates, workspace, log_dir) do
      {:ok, validation} -> {:blocked, reason, detail, validation}
      {:validation_failed, %{validation: validation}} -> {:blocked, reason, detail, validation}
      {:validation_cancelled, _summary} = cancelled -> cancelled
    end
  end

  @doc false
  @spec completed_delivery_evidence([map()]) :: {:complete | :incomplete, map()}
  def completed_delivery_evidence(events), do: DeliveryEvidence.completed(events)

  @doc false
  @spec refinement_completion_evidence([map()]) :: {:complete | :incomplete, map()}
  def refinement_completion_evidence(events), do: DeliveryEvidence.refinement(events)

  defp handoff(config, claim, %{codex: %{profile: "implementation"}} = payload, %{handoff: handoff} = codex)
       when is_map(handoff) do
    update = Map.put(codex.handoff, "target_state", "Ready to Merge")

    response =
      DynamicTool.execute("linear_task_update", update,
        issue: %Issue{id: Map.fetch!(claim, "issue_id")},
        profile: payload.codex.profile,
        session_id: codex.session_id,
        pull_request_proof_secret: codex.proof_secret,
        allowed_updates: Map.get(payload.handoff, "allowed_updates", %{}),
        audit_recorder: audit_recorder(config, claim),
        task_id: Map.fetch!(claim, "task_id"),
        graphql: &worker_graphql/2
      )

    case response do
      %{"success" => true} ->
        references = Map.fetch!(codex.handoff, "references")
        {:ok, references |> Map.take(["branch", "commit", "pr_url", "pr_proof"]) |> Map.put("linear_state", "Ready to Merge")}

      %{"success" => false, "output" => output} ->
        {:error, {:handoff_failed, output}}

      response ->
        {:error, {:handoff_failed, response}}
    end
  end

  defp handoff(_config, _claim, _payload, _codex), do: {:ok, %{}}

  defp audit_recorder(config, claim) do
    context = %{
      client: config.client_module,
      config: config,
      identity: Map.take(claim, ["worker_id", "session_id", "protocol_version"]),
      task_id: Map.fetch!(claim, "task_id"),
      correlation: %{
        "project_id" => Map.fetch!(claim, "project_id"),
        "run_id" => Map.fetch!(claim, "run_id"),
        "issue_id" => Map.fetch!(claim, "issue_id"),
        "issue_identifier" => Map.fetch!(claim, "issue_identifier"),
        "run_attempt" => Map.fetch!(claim, "run_attempt"),
        "task_id" => Map.fetch!(claim, "task_id"),
        "lease_id" => Map.fetch!(claim, "lease_id"),
        "lease_attempt" => Map.fetch!(claim, "lease_attempt"),
        "worker_id" => Map.fetch!(claim, "worker_id"),
        "worker_session_id" => Map.fetch!(claim, "session_id"),
        "assignment_id" => Map.fetch!(claim, "task_id")
      }
    }

    &LinearToolAuditRecorder.record(context, &1, &2)
  end

  defp recording_audit_recorder(config, claim, audit_key) do
    panel_recorder = audit_recorder(config, claim)

    fn attrs, payload ->
      Process.put(audit_key, [payload | Process.get(audit_key)])
      panel_recorder.(attrs, payload)
    end
  end

  # Worker payloads do not include database-backed tracker settings. Linear
  # access uses the worker's existing runtime token and the standard endpoint.
  defp worker_graphql(query, variables) do
    Client.graphql_with_auth(query, variables, RuntimeResolver.env_secret("LINEAR_API_KEY"), @linear_endpoint, [])
  end

  defp summary(config, claim, source, codex, validation) do
    %{
      envelope: Map.take(claim, ["task_id", "lease_id", "project_id", "run_id"]),
      source_revision: source.prepared_head,
      source: source,
      runtime_identity: %{image: config.image_reference, worker_source_revision: config.source_revision},
      codex: %{session_id: Map.get(codex, :session_id), duration_ms: codex.duration_ms, outcome: codex.status},
      validation: validation
    }
  end

  defp not_cancelled do
    if Process.get(:worker_cancelled) do
      :cancelled
    else
      receive do
        {:EXIT, from, :shutdown} when is_pid(from) ->
          Process.put(:worker_cancelled, true)
          :cancelled
      after
        0 -> :ok
      end
    end
  end

  defp cancelled_result do
    %{
      status: :cancelled,
      reason: :operator_requested,
      descendants_reaped: true,
      cleanup: :quarantined
    }
  end

  defp shell(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  defp source_query(operation, command, timeout_phase, failure, timeout, workspace, progress) do
    result = run_source_command(operation, command, timeout, workspace, progress)

    case result do
      %{status: :passed, detail: detail} ->
        complete_source_progress(progress, operation, "#{operation} completed")
        {:ok, detail}

      other ->
        source_query_error(operation, timeout_phase, failure, other, progress)
    end
  end

  defp source_query_error(operation, timeout_phase, failure, result, progress) do
    failed_source_progress(progress, operation, result.detail)

    case result do
      %{status: :cancelled} = cancelled -> cancelled
      %{status: :timed_out} = timed_out -> source_timeout(timeout_phase, operation, timed_out)
      failed -> {:error, {:source_preparation_failed, failure, failed}}
    end
  end

  defp preparation_error(failure, detail) do
    {:error, {:source_preparation_failed, failure, %{status: :failed, detail: detail}}}
  end

  defp source_preparation_failure(failure, detail) do
    operation = source_failure_operation(failure)

    evidence = %{
      phase: source_failure_phase(failure),
      command_status: "failed",
      operation: operation,
      detail: source_failure_detail(detail)
    }

    %{status: :failed, reason: :source_preparation_failed, detail: evidence.detail, failure_evidence: evidence}
  end

  defp source_failure_phase(failure)
       when failure in [:clone_failed, :default_branch_fetch_failed, :task_branch_fetch_failed, :history_deepen_failed],
       do: if(failure == :clone_failed, do: "clone_failed", else: "fetch_failed")

  defp source_failure_phase(_failure), do: "checkout_failed"

  defp source_failure_operation(failure) do
    failure
    |> Atom.to_string()
    |> String.replace_suffix("_failed", "")
  end

  defp source_failure_detail(%{detail: detail}) when is_binary(detail), do: source_failure_detail(detail)

  defp source_failure_detail(detail) when is_binary(detail) do
    detail
    |> SymphonyElixir.Redaction.credentials()
    |> WorkerResult.normalize_detail()
  end

  defp source_failure_detail(detail), do: detail |> inspect() |> WorkerResult.normalize_detail()

  defp sync_task_branch(
         {branch, default_branch, base_sha, task_sha},
         {depth, timeout, workspace, progress}
       ) do
    case ancestor?(base_sha, task_sha, "git_base_ancestor", timeout, workspace, progress) do
      {:ok, true} ->
        :ok

      {:ok, false} ->
        with :ok <-
               ensure_common_ancestor(
                 branch,
                 default_branch,
                 base_sha,
                 task_sha,
                 depth,
                 timeout,
                 workspace,
                 progress
               ) do
          merge_after_history(base_sha, task_sha, timeout, workspace, progress)
        end

      other ->
        other
    end
  end

  defp merge_after_history(base_sha, task_sha, timeout, workspace, progress) do
    case ancestor?(base_sha, task_sha, "git_base_ancestor", timeout, workspace, progress) do
      {:ok, true} ->
        :ok

      {:ok, false} ->
        source_command(
          "checkout_failed",
          "git_merge",
          "git -c user.name=Symphony -c user.email=symphony@localhost merge --no-edit #{shell(base_sha)}",
          timeout,
          workspace,
          progress,
          :task_branch_merge_failed
        )

      other ->
        other
    end
  end

  defp ensure_common_ancestor(branch, default_branch, base_sha, task_sha, depth, timeout, workspace, progress) do
    case merge_base_visible?(base_sha, task_sha, timeout, workspace, progress) do
      {:ok, true} ->
        :ok

      {:ok, false} ->
        deepen_history(branch, default_branch, base_sha, task_sha, depth, timeout, workspace, progress)

      other ->
        other
    end
  end

  defp deepen_history(branch, default_branch, base_sha, task_sha, depth, timeout, workspace, progress) do
    with {:ok, true} <- shallow_repository?(timeout, workspace, progress),
         :ok <-
           source_command(
             "fetch_failed",
             "git_deepen",
             deepen_command(branch, default_branch, depth),
             timeout,
             workspace,
             progress,
             :history_deepen_failed
           ) do
      ensure_common_ancestor(
        branch,
        default_branch,
        base_sha,
        task_sha,
        depth,
        timeout,
        workspace,
        progress
      )
    else
      {:ok, false} ->
        source_topology_invalid(branch, default_branch, base_sha, task_sha, depth)

      other ->
        other
    end
  end

  defp source_topology_invalid(branch, default_branch, base_sha, task_sha, depth) do
    {:blocked, :source_topology_invalid,
     %{
       phase: "checkout_failed",
       command_status: "failed",
       operation: "merge_base_exhausted",
       default_ref: "refs/remotes/origin/#{default_branch}",
       task_ref: "refs/remotes/origin/#{branch}",
       base_sha: base_sha,
       task_sha: task_sha,
       checkout_depth: depth,
       repository_shallow: false,
       detail: "complete histories have no common ancestor"
     }}
  end

  defp deepen_command(branch, default_branch, depth) do
    default_refspec = "+refs/heads/#{default_branch}:refs/remotes/origin/#{default_branch}"
    task_refspec = "+refs/heads/#{branch}:refs/remotes/origin/#{branch}"

    "git fetch --progress --no-tags --deepen #{depth} origin #{shell(default_refspec)} #{shell(task_refspec)}"
  end

  defp merge_base_visible?(base_sha, task_sha, timeout, workspace, progress) do
    operation = "git_merge_base"
    result = run_source_command(operation, "git merge-base #{shell(base_sha)} #{shell(task_sha)}", timeout, workspace, progress)

    case result do
      %{status: :passed} ->
        complete_source_progress(progress, operation, "merge base visible")
        {:ok, true}

      %{status: :failed, exit_code: 1} ->
        complete_source_progress(progress, operation, "merge base not visible")
        {:ok, false}

      other ->
        source_query_error(operation, "checkout_failed", :merge_base_failed, other, progress)
    end
  end

  defp ancestor?(ancestor, descendant, operation, timeout, workspace, progress) do
    result =
      run_source_command(
        operation,
        "git merge-base --is-ancestor #{shell(ancestor)} #{shell(descendant)}",
        timeout,
        workspace,
        progress
      )

    case result do
      %{status: :passed} ->
        complete_source_progress(progress, operation, "ancestor verified")
        {:ok, true}

      %{status: :failed, exit_code: 1} ->
        complete_source_progress(progress, operation, "ancestor not present")
        {:ok, false}

      other ->
        source_query_error(operation, "checkout_failed", :dag_ancestor_check_failed, other, progress)
    end
  end

  defp shallow_repository?(timeout, workspace, progress) do
    with {:ok, output} <-
           source_query(
             "git_shallow_check",
             "git rev-parse --is-shallow-repository",
             "checkout_failed",
             :shallow_repository_check_failed,
             timeout,
             workspace,
             progress
           ) do
      {:ok, String.trim(output) == "true"}
    end
  end

  defp verify_prepared_branch(default_ref, base_sha, task_sha, timeout, workspace, progress) do
    with {:ok, true} <- ancestor?(task_sha, "HEAD", "git_verify_task_ancestor", timeout, workspace, progress),
         {:ok, true} <- ancestor?(base_sha, "HEAD", "git_verify_base_ancestor", timeout, workspace, progress),
         {:ok, merge_base} <-
           source_query(
             "git_verify_default_merge_base",
             "git merge-base #{shell(default_ref)} HEAD",
             "checkout_failed",
             :default_merge_base_verification_failed,
             timeout,
             workspace,
             progress
           ),
         true <- String.trim(merge_base) == base_sha do
      :ok
    else
      {:ok, false} -> preparation_error(:dag_postcondition_failed, "prepared HEAD is missing a required ancestor")
      false -> preparation_error(:dag_postcondition_failed, "remote default merge base differs from captured base SHA")
      other -> other
    end
  end

  defp execution_failure({:source_preparation_failed, failure, detail}, nil),
    do: source_preparation_failure(failure, detail)

  defp execution_failure(reason, nil), do: %{status: :failed, reason: reason}
  defp execution_failure(reason, detail), do: %{status: :failed, reason: reason, detail: detail}

  defp task_branch_created(:ok, base_sha), do: {:ok, base_sha}
  defp task_branch_created(other, _base_sha), do: other

  defp resolve_source_commit(ref, failure, timeout, workspace, progress) do
    source_query(
      "git_resolve_commit",
      "git rev-parse --verify #{shell("#{ref}^{commit}")}",
      "checkout_failed",
      failure,
      timeout,
      workspace,
      progress
    )
  end

  defp resolve_current_branch(timeout, workspace, progress) do
    source_query(
      "git_current_branch",
      "git symbolic-ref --short HEAD",
      "checkout_failed",
      :prepared_branch_resolution_failed,
      timeout,
      workspace,
      progress
    )
  end

  defp trim_source_value({:ok, value}), do: {:ok, String.trim(value)}
  defp trim_source_value(other), do: other

  defp prepare_source(payload, depth, timeout, workspace, progress) do
    default_ref = "refs/remotes/origin/#{payload.default_branch}"

    with {:ok, base_sha} <-
           resolve_commit(default_ref, timeout, workspace, progress, :base_ref_resolution_failed),
         {:ok, task_sha, context} <- prepare_task_branch(payload, base_sha, depth, timeout, workspace, progress),
         {:ok, prepared_head} <-
           resolve_commit("HEAD", timeout, workspace, progress, :prepared_head_resolution_failed),
         {:ok, prepared_branch} <- current_branch({timeout, workspace, progress}) do
      {:ok,
       Map.merge(context, %{
         base_sha: base_sha,
         default_branch: payload.default_branch,
         prepared_head: prepared_head,
         task_sha: task_sha,
         task_branch: prepared_branch
       })}
    end
  end
end
