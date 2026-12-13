defmodule SymphonyElixir.Orchestrator.EventsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Codex.AppServer
  alias SymphonyElixir.Config
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.ExecutionBackend
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.Orchestrator.Events
  alias SymphonyElixir.RunAdmission
  alias SymphonyElixir.RunFailure
  alias SymphonyElixir.Worker.{Client, ExecutionPayload, Executor, Payload, Runtime}
  alias SymphonyElixir.WorkerResult

  test "issue attrs include the persisted issue snapshot" do
    issue =
      issue(
        labels: ["bug"],
        team_key: "KRN",
        project_slug: "koroni",
        dispatch_scope: %{linear_team_key: "KRN", linear_project_slug: nil, fallback_project_slug: "project-a"},
        context_source: "linear_project",
        symphony_project_id: "project-1",
        symphony_project_slug: "project-a"
      )

    assert Events.issue_attrs(issue) == %{
             tracker_issue_id: "issue-1",
             identifier: "MT-1",
             title: "Fix it",
             url: "https://linear.example/MT-1",
             labels: %{"values" => ["bug"]},
             snapshot: %{
               "id" => "issue-1",
               "identifier" => "MT-1",
               "title" => "Fix it",
               "description" => "Description",
               "priority" => 1,
               "state" => "Ready",
               "url" => "https://linear.example/MT-1",
               "labels" => ["bug"],
               "execution_requirement" => "default",
               "required_capabilities" => [],
               "routing_status" => "eligible_default",
               "routing_reason" => nil,
               "eligible_probe_count" => 0,
               "selected_probe_id" => nil,
               "routing_since_at" => nil,
               "linear_team_key" => "KRN",
               "linear_project_slug" => "koroni",
               "dispatch_scope" => %{
                 "linear_team_key" => "KRN",
                 "linear_project_slug" => nil,
                 "fallback_project_slug" => "project-a"
               },
               "context_source" => "linear_project",
               "symphony_project_id" => "project-1",
               "symphony_project_slug" => "project-a"
             }
           }
  end

  test "run and assignment payload attrs preserve existing contract" do
    issue = issue()

    run = %{id: "run-1", project_id: "project-1"}
    admission = admission()

    run_attrs = Events.run_attrs(issue, admission, 2)
    assert run_attrs.issue_identifier == "MT-1"
    assert run_attrs.status == "running"
    assert run_attrs.execution_mode == "worker"
    assert run_attrs.execution_requirement == "default"
    assert run_attrs.execution_surface == "container_worker"
    assert run_attrs.execution_evidence_recorded
    assert run_attrs.attempt == 2

    assignment_attrs =
      SymphonyElixir.Config.with_workflow_context(workflow_context(), fn ->
        Events.worker_assignment_payload(issue, run, admission, "Prompt", "implementation")
      end)

    payload = assignment_attrs.payload

    assert payload["issue"]["identifier"] == "MT-1"
    assert payload["prompt"] == "Prompt"
    assert payload["workflow_profile"] == "implementation"
    assert payload["execution_mode"] == "worker"

    assert Enum.map(payload["required_gates"], & &1["command"]) == [
             "scripts/check.sh",
             "scripts/unit.sh",
             "scripts/dialyzer.sh"
           ]

    assert payload["source"] == %{
             "repository" => "https://decision.example/repo.git",
             "default_branch" => "trunk",
             "implementation_branch" => "feature/mt-1",
             "source_strategy" => "clone",
             "checkout_depth" => 7
           }

    assert Map.has_key?(payload, "repository") == false
    assert payload["codex"]["model"] == "gpt-6-luna"
    assert payload["codex"]["reasoning_effort"] == "xhigh"
    assert payload["limits"]["stall_timeout_ms"] == 600_000
    assert payload["limits"]["initialize_timeout_ms"] == 61_001
    assert payload["limits"]["retry_backoff_ms"] == 300_000
    assert recursively_has_key?(payload, "workflow_version_id") == false
  end

  test "assignment gates follow the resolved workflow profile" do
    configured_gates = workflow_context().config["project"]["required_gates"]

    for gates <- [configured_gates, []] do
      {implementation, refinement, project_gates} =
        Config.with_workflow_context(workflow_context_with_gates(gates), fn ->
          implementation_profile = Config.workflow_profile_for_state("In Progress")
          refinement_profile = Config.workflow_profile_for_state("Refining")

          implementation =
            Events.worker_assignment_payload(
              issue(state: "In Progress"),
              %{id: "run-implementation", project_id: "project-1"},
              admission(),
              "Prompt",
              implementation_profile
            )

          refinement =
            Events.worker_assignment_payload(
              issue(state: "Refining"),
              %{id: "run-refinement", project_id: "project-1"},
              admission(),
              "Prompt",
              refinement_profile
            )

          {implementation, refinement, Config.settings!().project.required_gates}
        end)

      assert implementation.payload["workflow_profile"] == "implementation"
      assert implementation.payload["required_gates"] == project_gates
      assert refinement.payload["workflow_profile"] == "refinement"
      assert refinement.payload["required_gates"] == []
    end
  end

  test "event attrs cover run and workspace events" do
    issue = issue()
    run = %{id: "run-1"}
    running_entry = %{identifier: "MT-1", run_id: "run-1", workspace_path: "/tmp/work", worker_host: "worker-a"}

    assert Events.run_started_event(issue, run, "worker-a") ==
             Events.event_attrs("run.started", "MT-1", %{issue_id: "issue-1", run_id: "run-1", worker_host: "worker-a"}, "run-1")

    failure = RunFailure.classify({:runtime_failure, %{reason: "worker_error", detail: "boom"}})

    assert Events.run_finished_event(running_entry, "failed", failure).payload == %{
             run_id: "run-1",
             failure_reason: "runtime_failure",
             failure_evidence: %{"detail" => "boom", "reason" => "worker_error"}
           }

    assert Events.workspace_attrs(running_entry) == %{
             issue_identifier: "MT-1",
             path: "/tmp/work",
             host: "worker-a",
             status: "active"
           }

    assert Events.workspace_created_event(running_entry).payload == %{path: "/tmp/work", host: "worker-a"}
  end

  defp issue(attrs \\ []) do
    struct!(
      Issue,
      Keyword.merge(
        [
          id: "issue-1",
          identifier: "MT-1",
          title: "Fix it",
          description: "Description",
          priority: 1,
          state: "Ready",
          url: "https://linear.example/MT-1",
          branch_name: "feature/mt-1",
          labels: []
        ],
        attrs
      )
    )
  end

  defp workflow_context do
    %{
      config: %{
        "project" => %{
          "repository_url" => "https://github.com/openai/symphony",
          "default_branch" => "main",
          "source_strategy" => "clone",
          "checkout_depth" => 1,
          "required_gates" => default_required_gates()
        },
        "workspace" => %{"initialize_timeout_ms" => 60_000},
        "codex" => %{
          "model" => "gpt-6-luna",
          "reasoning_effort" => "xhigh"
        }
      },
      prompt_template: "Prompt"
    }
  end

  defp workflow_context_with_gates(required_gates) do
    put_in(workflow_context().config["project"]["required_gates"], required_gates)
  end

  defp default_required_gates do
    [
      %{"name" => "check", "command" => "scripts/check.sh", "timeout_ms" => 300_000},
      %{"name" => "unit", "command" => "scripts/unit.sh", "timeout_ms" => 1_800_000},
      %{"name" => "dialyzer", "command" => "scripts/dialyzer.sh", "timeout_ms" => 1_800_000}
    ]
  end

  defp admission do
    %RunAdmission{
      execution_mode: "worker",
      workspace_authority: {:http_worker, "worker-1", "session-1"},
      source: %{
        repository: "https://decision.example/repo.git",
        default_branch: "trunk",
        implementation_branch: "feature/mt-1",
        source_strategy: "clone",
        checkout_depth: 7
      },
      limits: %{
        initialize_timeout_ms: 61_001,
        max_turns: 20,
        max_failure_retries: 3,
        retry_backoff_ms: 300_000,
        turn_timeout_ms: 3_600_000,
        read_timeout_ms: 5_000,
        stall_timeout_ms: 600_000
      }
    }
  end

  defp recursively_has_key?(map, key) when is_map(map) do
    Map.has_key?(map, key) or Enum.any?(Map.values(map), &recursively_has_key?(&1, key))
  end

  defp recursively_has_key?(list, key) when is_list(list), do: Enum.any?(list, &recursively_has_key?(&1, key))
  defp recursively_has_key?(_value, _key), do: false

  defp fake_backend do
    %ExecutionBackend{
      start_session: &open_fake_session/2,
      run_turn: &run_fake_turn/4,
      stop_session: &close_fake_session/1
    }
  end

  defp open_fake_session(workspace, opts) do
    notify = Keyword.fetch!(opts, :on_message)
    notify.(%{event: :opened, workspace: workspace, model: Config.settings!().codex.model})
    {:ok, {self(), notify}}
  end

  defp run_fake_turn({pid, notify}, prompt, issue, opts) do
    notify.(%{event: :session_started, session_id: "session", prompt: prompt, issue: issue.identifier, pid: pid})
    usage = %{"total" => %{"input_tokens" => 7, "output_tokens" => 3, "total_tokens" => 10}}
    notify.(%{event: :notification, payload: %{"method" => "thread/tokenUsage/updated", "params" => %{"tokenUsage" => usage}}})

    receive do
      :complete ->
        recorder = opts[:dynamic_tool_opts][:audit_recorder]
        :ok = recorder.(%{event_type: "tool"}, %{tool: "linear_task_update", status: "success", arguments: %{"target_state" => "Needs Refinement Review"}})
        {:ok, %{session_id: "session"}}

      :cancel ->
        {:error, :cancelled}

      {status, _} = result when status in [:error, :blocked] ->
        result
    end
  end

  defp close_fake_session({pid, notify}) do
    if pid != self(), do: send(pid, :cancel)
    notify.(%{event: :closed, owner: self()})
    :ok
  end

  @tag :execution_backend
  test "default and explicit agent profiles select Codex through the Panel and worker" do
    profiles = Schema.default_profiles()

    for config <- [%{}, %{"profiles" => put_in(profiles, ["refinement", "executor", "type"], "codex_agent")}] do
      {execution, payload} = backend_assignment(config)
      assert execution["backend"] == "codex_agent"
      assert payload.backend.run_turn == (&AppServer.run_turn/4)
      assert payload.codex.config["model"] == "gpt-6-luna"
      assert payload.codex.config["reasoning_effort"] == "xhigh"
      assert payload.codex.config["turn_timeout_ms"] == 3_600_000
    end
  end

  @tag :execution_backend
  test "Panel captures the selected executor and the worker requires a known backend" do
    profiles = put_in(Schema.default_profiles(), ["refinement", "executor", "type"], "backend_action")
    {execution, payload} = backend_assignment(%{"profiles" => profiles})
    assert execution["backend"] == "backend_action"
    assert payload.backend.start_session == (&AppServer.start_session/2)

    for invalid <- [Map.delete(execution, "backend"), Map.put(execution, "backend", "unknown")] do
      assert Payload.parse(invalid) == {:error, {:invalid_execution_payload, "backend is invalid"}}
    end
  end

  @tag :execution_backend
  test "worker forwards backend events and usage, then closes each session with the classified terminal result" do
    for {signal, status, event, expected} <- [
          {:complete, :completed, "task.completed", :completed},
          {{:error, {:codex_turn_failed, "failed"}}, :failed, "task.failed", "codex_turn_failed"},
          {{:error, :turn_timeout}, :failed, "task.failed", "budget_exhausted"},
          {:cancel, :cancelled, "task.cancelled", "cancelled"}
        ] do
      {task, config, claim, prompt} = start_backend_task()
      assert_receive {"codex_starting", %{}}, 1_000
      assert_receive {"codex_update", %{codex: %{event: :opened, workspace: "workspace", model: "gpt-6-luna"}}}
      assert_receive {"codex_session_started", %{session_id: "session", codex: %{pid: pid, prompt: ^prompt, issue: "MT-1"}}}
      assert_receive {"codex_update", %{codex: %{event: :notification, payload: usage}}}
      assert usage["method"] == "thread/tokenUsage/updated"
      assert get_in(usage, ["params", "tokenUsage", "total"]) == %{"input_tokens" => 7, "output_tokens" => 3, "total_tokens" => 10}

      ref = Process.monitor(pid)
      if signal == :cancel, do: Process.exit(task.pid, :shutdown), else: send(pid, signal)
      result = Task.await(task)
      assert result.status == status
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert_receive {"codex_update", %{codex: %{event: :closed, owner: ^pid}}}

      if signal == :cancel do
        owner = task.pid
        assert_receive {"codex_update", %{codex: %{event: :closed, owner: ^owner}}}
      end

      summary = Runtime.host_terminal_summary(result, config, claim)
      terminal = RunFailure.from_worker_summary(event, summary)
      assert if(terminal == :completed, do: terminal, else: terminal.classification) == expected
    end
  end

  @tag :execution_backend
  test "Panel accepts worker blocks with the original turn reason and codex phase" do
    for reason <- [:turn_input_required, :approval_required] do
      {task, config, claim, _prompt} = start_backend_task()
      assert_receive {"codex_session_started", %{codex: %{pid: pid}}}, 1_000
      detail = %{"id" => "request"}
      send(pid, {:blocked, %{reason: reason, detail: detail, references: %{}}})
      result = Task.await(task)
      assert result.detail == detail
      assert_receive {"codex_update", %{codex: %{event: :closed, owner: ^pid}}}

      summary = Runtime.host_terminal_summary(result, config, claim)
      assert summary["reason"] == Atom.to_string(reason)
      assert summary["phase"] == "codex"
      assert summary["outcome"] == "blocked"
      assert WorkerResult.validate_event("task.failed", %{"summary" => summary}) == {:ok, summary}
      assert {:blocked, %RunFailure{classification: "runtime_failure"}} = WorkerResult.terminal_outcome("task.failed", summary)
    end
  end

  defp backend_assignment(overrides) do
    context = workflow_context()
    workflow = %{context | config: Map.merge(context.config, overrides)}

    assignment =
      Config.with_workflow_context(workflow, fn ->
        Events.worker_assignment_payload(issue(state: "Refining"), %{id: "run", project_id: "project"}, admission(), "Refine", "refinement")
      end)

    execution = ExecutionPayload.from_task_payload(assignment.payload)
    assert {:ok, payload} = Payload.parse(execution)
    {execution, payload}
  end

  defp start_backend_task do
    owner = self()
    {execution, payload} = backend_assignment(%{})

    config = %{
      client_module: Client,
      panel_url: "http://127.0.0.1",
      request_options: [plug: fn conn -> Req.Test.json(conn, %{}) end],
      workspace_root: "root",
      image_reference: "fixture",
      source_revision: "revision"
    }

    claim = %{
      "execution" => execution,
      "run_id" => "run",
      "project_id" => "project",
      "task_id" => "task",
      "issue_id" => "issue-1",
      "issue_identifier" => "MT-1",
      "run_attempt" => 1,
      "lease_id" => "lease",
      "lease_attempt" => 1,
      "worker_id" => "worker",
      "session_id" => "session"
    }

    task =
      Task.async(fn ->
        Process.flag(:trap_exit, true)
        progress = fn phase, attrs -> send(owner, {phase, attrs}) end
        Executor.execute_prepared_payload(config, claim, %{payload | backend: fake_backend()}, "workspace", progress)
      end)

    {task, config, claim, payload.codex.prompt}
  end
end
