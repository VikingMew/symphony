defmodule SymphonyElixir.WorkerTerminalOutcomeTest do
  use SymphonyElixir.TestSupport
  import SymphonyElixir.TestSupport.RetryTimerAssertions

  alias SymphonyElixir.Config.ProjectAuthority
  alias SymphonyElixir.RunFailure
  alias SymphonyElixir.TestSupport.FakePersistence
  alias SymphonyElixirWeb.WorkerApiController

  defmodule LinearClient do
    @moduledoc false

    def fetch_candidate_issues, do: {:ok, []}
    def fetch_issues_by_states(_states), do: {:ok, []}
    def fetch_issue_states_by_ids(_issue_ids), do: {:ok, []}

    def graphql(query, variables) do
      cond do
        query =~ "SymphonyCreateComment" ->
          send(test_pid(), {:linear_comment, variables.issueId, variables.body})

          case Application.get_env(:symphony_elixir, :worker_terminal_linear_failure) do
            :comment -> {:error, :comment_down}
            _ -> {:ok, %{"data" => %{"commentCreate" => %{"success" => true}}}}
          end

        query =~ "SymphonyResolveStateId" ->
          send(test_pid(), {:linear_state_lookup, variables.issueId, variables.stateName})

          {:ok,
           %{
             "data" => %{
               "issue" => %{
                 "team" => %{
                   "states" => %{"nodes" => [%{"id" => "state-blocked"}]}
                 }
               }
             }
           }}

        query =~ "SymphonyUpdateIssueState" ->
          send(test_pid(), {:linear_state_update, variables.issueId, variables.stateId})

          case Application.get_env(:symphony_elixir, :worker_terminal_linear_failure) do
            :transition -> {:error, :transition_down}
            _ -> {:ok, %{"data" => %{"issueUpdate" => %{"success" => true}}}}
          end
      end
    end

    defp test_pid do
      Application.fetch_env!(:symphony_elixir, :worker_terminal_outcome_test_pid)
    end
  end

  setup do
    previous_linear_client = Application.get_env(:symphony_elixir, :linear_client_module)
    Application.put_env(:symphony_elixir, :linear_client_module, LinearClient)
    Application.put_env(:symphony_elixir, :worker_terminal_outcome_test_pid, self())

    on_exit(fn ->
      restore_app_env(:linear_client_module, previous_linear_client)
      Application.delete_env(:symphony_elixir, :worker_terminal_outcome_test_pid)
      Application.delete_env(:symphony_elixir, :worker_terminal_linear_failure)
    end)

    :ok
  end

  for {reason, validation} <- [{"semantic_conflict", "pending"}, {"non_zero", "failed"}, {"handoff_failed", "passed"}] do
    test "conflict recovery #{reason} persists a decision and transitions Linear to Blocked immediately" do
      {orchestrator, pid} = start_orchestrator(max_failure_retries: 3)
      issue_id = "issue-recovery"
      identifier = "SYM-RECOVERY"
      put_persisted_issue(issue_id, identifier)
      put_running(pid, issue_id, identifier, run_id: "recovery-run")
      summary = %{"reason" => unquote(reason), "validation_status" => unquote(validation), "outcome" => "blocked"}
      failure = RunFailure.from_worker_summary("task.failed", summary)
      Orchestrator.worker_task_finished(issue_id, {:blocked, failure}, orchestrator)
      state = :sys.get_state(pid)
      assert state.retry_attempts == %{}
      assert state.blocked[issue_id].state == "Blocked"
      decision = FakePersistence.get_issue_by_identifier(identifier).blocking_decision
      assert decision["evidence"]["reason"] == unquote(reason)
      assert decision["run_id"] == "recovery-run"
      assert decision["transition_status"] == "completed"
      assert_receive {:linear_state_lookup, ^issue_id, "Blocked"}
      assert_receive {:linear_state_update, ^issue_id, "state-blocked"}
    end
  end

  test "exhausted worker failures deliver blocker with the running issue project context" do
    {orchestrator, pid} = start_orchestrator(max_failure_retries: 1)
    {project_a, _project_b} = setup_multi_project_without_default()
    project_id = project_a.id
    assert {:error, :missing_project_context} = WorkflowStore.current()
    assert {:error, :missing_project_context} = Config.settings()

    issue_id = "issue-worker-failed-multi-project"
    identifier = "SYM-WORKER-FAILED-MULTI"
    put_persisted_issue(issue_id, identifier)

    put_running(pid, issue_id, identifier,
      retry_attempt: 0,
      run_id: "run-worker-failed-multi-1",
      project_id: project_id
    )

    Orchestrator.worker_task_finished(
      issue_id,
      {:failed, "transient worker failure"},
      orchestrator
    )

    first = :sys.get_state(pid)
    assert first.failure_counts == %{issue_id => 1}
    assert first.retry_attempts[issue_id].project_id == project_id

    put_running(pid, issue_id, identifier,
      retry_attempt: 1,
      run_id: "run-worker-failed-multi-2",
      project_id: project_id
    )

    Orchestrator.worker_task_finished(
      issue_id,
      {:failed, "persistent worker failure"},
      orchestrator
    )

    exhausted = :sys.get_state(pid)
    assert Process.alive?(pid)
    assert exhausted.running == %{}
    assert exhausted.retry_attempts == %{}
    assert %{reason: "budget_exhausted", project_id: ^project_id} = exhausted.blocked[issue_id]

    persisted = FakePersistence.get_issue_by_identifier(identifier)
    assert persisted.snapshot["state"] == "Ready"
    assert persisted.blocking_decision["origin_state"] == "In Progress"
    assert persisted.blocking_decision["comment_status"] == "completed"
    assert persisted.blocking_decision["transition_status"] == "completed"

    assert_receive {:linear_comment, ^issue_id, comment}
    assert comment =~ "budget_exhausted"
    assert_receive {:linear_state_lookup, ^issue_id, "Blocked"}
    assert_receive {:linear_state_update, ^issue_id, "state-blocked"}
  end

  test "blocking delivery comment failures persist failed evidence without killing orchestrator" do
    {orchestrator, pid} = start_orchestrator(max_failure_retries: 0)
    {project_a, _project_b} = setup_multi_project_without_default()
    project_id = project_a.id
    Application.put_env(:symphony_elixir, :worker_terminal_linear_failure, :comment)
    assert {:error, :missing_project_context} = Config.settings()

    issue_id = "issue-worker-comment-failure"
    identifier = "SYM-WORKER-COMMENT-FAILURE"
    put_persisted_issue(issue_id, identifier)

    put_running(pid, issue_id, identifier,
      retry_attempt: 0,
      run_id: "run-worker-comment-failure",
      project_id: project_id
    )

    log =
      capture_log(fn ->
        Orchestrator.worker_task_finished(issue_id, {:failed, "persistent worker failure"}, orchestrator)
        state = :sys.get_state(pid)
        assert %{reason: "budget_exhausted", project_id: ^project_id} = state.blocked[issue_id]
      end)

    assert Process.alive?(pid)
    persisted = FakePersistence.get_issue_by_identifier(identifier)
    assert persisted.snapshot["state"] == "Ready"
    assert persisted.blocking_decision["comment_status"] == %{"failed" => ":comment_down"}
    assert persisted.blocking_decision["transition_status"] == "completed"
    assert log =~ "Blocking decision delivery step failed"
    assert_receive {:linear_state_update, ^issue_id, "state-blocked"}
  end

  test "blocking delivery transition failures persist failed evidence without killing orchestrator" do
    {orchestrator, pid} = start_orchestrator(max_failure_retries: 0)
    {project_a, _project_b} = setup_multi_project_without_default()
    project_id = project_a.id
    Application.put_env(:symphony_elixir, :worker_terminal_linear_failure, :transition)
    assert {:error, :missing_project_context} = Config.settings()

    issue_id = "issue-worker-transition-failure"
    identifier = "SYM-WORKER-TRANSITION-FAILURE"
    put_persisted_issue(issue_id, identifier)

    put_running(pid, issue_id, identifier,
      retry_attempt: 0,
      run_id: "run-worker-transition-failure",
      project_id: project_id
    )

    log =
      capture_log(fn ->
        Orchestrator.worker_task_finished(issue_id, {:failed, "persistent worker failure"}, orchestrator)
        state = :sys.get_state(pid)

        assert %{reason: "budget_exhausted", state: "In Progress", project_id: ^project_id} =
                 state.blocked[issue_id]
      end)

    assert Process.alive?(pid)
    persisted = FakePersistence.get_issue_by_identifier(identifier)
    assert persisted.snapshot["state"] == "Ready"
    assert persisted.blocking_decision["origin_state"] == "In Progress"
    assert persisted.blocking_decision["comment_status"] == "completed"
    assert persisted.blocking_decision["transition_status"] == %{"failed" => ":transition_down"}
    assert log =~ "Blocking decision delivery step failed"
    assert_receive {:linear_comment, ^issue_id, _comment}
  end

  test "blocking delivery workflow lookup failures persist failed evidence without killing orchestrator" do
    {orchestrator, pid} = start_orchestrator()
    setup_multi_project_without_default()
    assert {:error, :missing_project_context} = Config.settings()

    issue_id = "issue-worker-workflow-failure"
    identifier = "SYM-WORKER-WORKFLOW-FAILURE"
    put_persisted_issue(issue_id, identifier)

    put_running(pid, issue_id, identifier,
      retry_attempt: 0,
      run_id: "run-worker-workflow-failure",
      project_id: "missing-project"
    )

    log =
      capture_log(fn ->
        Orchestrator.worker_task_finished(issue_id, {:blocked, "operator blocker"}, orchestrator)
        state = :sys.get_state(pid)
        assert %{reason: "runtime_failure", state: "In Progress", project_id: "missing-project"} = state.blocked[issue_id]
      end)

    assert Process.alive?(pid)
    persisted = FakePersistence.get_issue_by_identifier(identifier)
    assert persisted.snapshot["state"] == "Ready"
    assert persisted.blocking_decision["origin_state"] == "In Progress"
    assert %{"failed" => comment_failure} = persisted.blocking_decision["comment_status"]
    assert %{"failed" => transition_failure} = persisted.blocking_decision["transition_status"]
    assert comment_failure =~ "workflow_context_unavailable"
    assert transition_failure =~ "workflow_context_unavailable"
    assert log =~ "Blocking decision delivery step failed"
    refute_receive {:linear_comment, ^issue_id, _comment}, 100
    refute_receive {:linear_state_update, ^issue_id, _state_id}, 100
  end

  test "failed worker outcomes back off and exhaust the shared failure budget" do
    {orchestrator, pid} = start_orchestrator(max_failure_retries: 1)
    issue_id = "issue-worker-failed"
    identifier = "SYM-WORKER-FAILED"
    put_persisted_issue(issue_id, identifier)
    put_running(pid, issue_id, identifier, retry_attempt: 0, run_id: "run-worker-failed-1")

    trace_retry_timers(pid)

    {first, log} =
      with_log(fn ->
        Orchestrator.worker_task_finished(
          issue_id,
          {:failed, "transient worker failure"},
          orchestrator
        )

        :sys.get_state(pid)
      end)

    assert first.failure_counts == %{issue_id => 1}
    assert first.running == %{}

    assert %{
             attempt: 1,
             failure_count: 1,
             error: first_error,
             due_at_ms: due_at_ms
           } = first.retry_attempts[issue_id]

    assert first_error == "runtime_failure"
    assert is_integer(due_at_ms)
    assert log =~ "in 10000ms (attempt 1)"
    assert_retry_delay(pid, issue_id, first.retry_attempts[issue_id], 10_000)
    retry_token = first.retry_attempts[issue_id].retry_token

    assert [
             %{
               issue_id: ^issue_id,
               identifier: ^identifier,
               attempt: 1,
               error: snapshot_error
             }
           ] = Orchestrator.snapshot(orchestrator, 100).retrying

    assert snapshot_error == "runtime_failure"

    put_running(pid, issue_id, identifier,
      retry_attempt: 1,
      run_id: "run-worker-failed-2"
    )

    Orchestrator.worker_task_finished(
      issue_id,
      {:failed, "persistent worker failure"},
      orchestrator
    )

    exhausted = :sys.get_state(pid)
    assert exhausted.running == %{}
    assert exhausted.retry_attempts == %{}
    assert %{reason: "budget_exhausted"} = exhausted.blocked[issue_id]

    assert [
             %{
               issue_id: ^issue_id,
               identifier: ^identifier,
               run_id: "run-worker-failed-2",
               reason: "budget_exhausted",
               detail: blocked_detail
             }
           ] = Orchestrator.snapshot(orchestrator, 100).blocked

    assert blocked_detail["detail"] == "persistent worker failure"
    assert blocked_detail["failure_attempt"] == 2
    assert blocked_detail["cause"] == "runtime_failure"

    persisted = FakePersistence.get_issue_by_identifier(identifier)
    assert persisted.snapshot["state"] == "Ready"
    assert persisted.blocking_decision["reason"] == "budget_exhausted"
    assert persisted.blocking_decision["evidence"]["detail"] == "persistent worker failure"
    assert persisted.blocking_decision["evidence"]["failure_attempt"] == 2

    assert_receive {:linear_comment, ^issue_id, comment}
    assert comment =~ "budget_exhausted"
    assert_receive {:linear_state_lookup, ^issue_id, "Blocked"}
    assert_receive {:linear_state_update, ^issue_id, "state-blocked"}

    send(pid, {:retry_issue, issue_id, retry_token})
    after_stale_retry = :sys.get_state(pid)
    assert after_stale_retry.running == %{}
    assert after_stale_retry.retry_attempts == %{}
    assert after_stale_retry.blocked[issue_id].run_id == "run-worker-failed-2"
  end

  test "structured handoff blockers persist and deliver immediately without entering the budget" do
    {orchestrator, pid} = start_orchestrator(max_failure_retries: 2)
    issue_id = "issue-worker-blocked"
    identifier = "SYM-WORKER-BLOCKED"
    put_persisted_issue(issue_id, identifier)
    put_running(pid, issue_id, identifier, run_id: "run-worker-blocked")

    outcome =
      WorkerApiController.terminal_outcome("task.failed", %{
        "outcome" => "blocked",
        "reason" => "handoff_failed",
        "detail" => ~s({"marker":"需宿主 push","patch_path":"SYM-110.patch"}),
        "validation_status" => "failed",
        "gates" => [%{"name" => "check", "status" => "failed"}]
      })

    assert {:blocked, %RunFailure{classification: "contract_violation"}} = outcome
    Orchestrator.worker_task_finished(issue_id, outcome, orchestrator)

    state = :sys.get_state(pid)
    assert state.failure_counts == %{}
    assert state.retry_attempts == %{}

    assert %{
             reason: "contract_violation",
             detail: %{"reason" => "handoff_failed", "outcome" => "blocked"}
           } = state.blocked[issue_id]

    assert [
             %{
               issue_id: ^issue_id,
               identifier: ^identifier,
               run_id: "run-worker-blocked",
               reason: "contract_violation",
               detail: %{
                 "reason" => "handoff_failed",
                 "detail" => ~s({"marker":"需宿主 push","patch_path":"SYM-110.patch"})
               }
             }
           ] = Orchestrator.snapshot(orchestrator, 100).blocked

    persisted = FakePersistence.get_issue_by_identifier(identifier)
    assert persisted.snapshot["state"] == "Ready"
    assert persisted.blocking_decision["reason"] == "contract_violation"
    assert persisted.blocking_decision["evidence"]["reason"] == "handoff_failed"
    assert persisted.blocking_decision["evidence"]["detail"] =~ "SYM-110.patch"

    assert_receive {:linear_comment, ^issue_id, comment}
    assert comment =~ "SYM-110.patch"
    assert_receive {:linear_state_lookup, ^issue_id, "Blocked"}
    assert_receive {:linear_state_update, ^issue_id, "state-blocked"}
  end

  test "source topology blockers persist immediately without consuming the failure budget" do
    {orchestrator, pid} = start_orchestrator(max_failure_retries: 2)
    issue_id = "issue-source-topology"
    identifier = "SYM-SOURCE-TOPOLOGY"
    put_persisted_issue(issue_id, identifier)
    put_running(pid, issue_id, identifier, run_id: "run-source-topology")

    evidence = %{
      "phase" => "checkout_failed",
      "command_status" => "failed",
      "operation" => "merge_base_exhausted",
      "default_ref" => "refs/remotes/origin/main",
      "task_ref" => "refs/remotes/origin/feature",
      "base_sha" => "base-sha",
      "task_sha" => "task-sha",
      "checkout_depth" => 1,
      "repository_shallow" => false,
      "detail" => "complete histories have no common ancestor"
    }

    outcome =
      WorkerApiController.terminal_outcome("task.failed", %{
        "phase" => "source_preparation",
        "outcome" => "blocked",
        "reason" => "source_topology_invalid",
        "failure_evidence" => evidence
      })

    assert {:blocked, %RunFailure{classification: "source_preparation_timeout", evidence: ^evidence}} = outcome
    Orchestrator.worker_task_finished(issue_id, outcome, orchestrator)

    state = :sys.get_state(pid)
    assert state.failure_counts == %{}
    assert state.retry_attempts == %{}
    assert %{reason: "source_preparation_timeout", detail: ^evidence} = state.blocked[issue_id]

    persisted = FakePersistence.get_issue_by_identifier(identifier)
    assert persisted.blocking_decision["reason"] == "source_preparation_timeout"
    assert persisted.blocking_decision["evidence"] == evidence
    assert_receive {:linear_comment, ^issue_id, comment}
    assert comment =~ "merge_base_exhausted"
    assert_receive {:linear_state_lookup, ^issue_id, "Blocked"}
    assert_receive {:linear_state_update, ^issue_id, "state-blocked"}
  end

  test "blocked worker outcome without a running entry releases the claim" do
    {orchestrator, pid} = start_orchestrator()
    issue_id = "issue-worker-restarted"

    :sys.replace_state(pid, fn state ->
      %{
        state
        | claimed: MapSet.put(state.claimed, issue_id),
          failure_counts: Map.put(state.failure_counts, issue_id, 1)
      }
    end)

    Orchestrator.worker_task_finished(issue_id, {:blocked, "opaque blocker"}, orchestrator)

    state = :sys.get_state(pid)
    assert state.claimed == MapSet.new()
    assert state.failure_counts == %{}
    assert state.completed == MapSet.new([issue_id])
  end

  test "successful and cancelled worker outcomes clear their failure chains" do
    {orchestrator, pid} = start_orchestrator()
    success_id = "issue-worker-success"
    cancelled_id = "issue-worker-cancelled"

    :sys.replace_state(pid, fn state ->
      %{
        state
        | claimed: MapSet.new([success_id, cancelled_id]),
          failure_counts: %{success_id => 2, cancelled_id => 1}
      }
    end)

    Orchestrator.worker_task_finished(success_id, :success, orchestrator)
    Orchestrator.worker_task_finished(cancelled_id, :cancelled, orchestrator)

    state = :sys.get_state(pid)
    assert state.failure_counts == %{}
    assert state.claimed == MapSet.new()
    assert state.completed == MapSet.new([success_id, cancelled_id])
  end

  test "controller derives terminal outcomes from event type and summary only" do
    evidence = %{"reason" => "handoff_failed", "detail" => "opaque detail"}

    assert WorkerApiController.terminal_outcome("task.completed", %{}) == :success

    assert WorkerApiController.terminal_outcome(
             "task.failed",
             %{"outcome" => "succeeded", "reason" => "completed"}
           ) == :success

    assert WorkerApiController.terminal_outcome(
             "task.cancelled",
             Map.put(evidence, "outcome", "cancelled")
           ) == :cancelled

    assert {:blocked,
            %RunFailure{
              classification: "contract_violation",
              evidence: %{"reason" => "handoff_failed", "detail" => "opaque detail"}
            }} =
             WorkerApiController.terminal_outcome(
               "task.failed",
               Map.put(evidence, "outcome", "blocked")
             )

    assert {:failed, %RunFailure{classification: "contract_violation"}} =
             WorkerApiController.terminal_outcome(
               "task.failed",
               Map.put(evidence, "outcome", "failed")
             )

    assert {:failed, %RunFailure{classification: "contract_violation"}} =
             WorkerApiController.terminal_outcome("task.failed", evidence)

    assert {:failed, %RunFailure{classification: "contract_violation"}} =
             WorkerApiController.terminal_outcome(
               "task.failed",
               Map.put(evidence, "outcome", "unknown")
             )
  end

  test "missing and unknown controller outcomes consume failure attempts" do
    {orchestrator, pid} = start_orchestrator(max_failure_retries: 2)

    outcomes = [
      {"issue-missing-outcome", "SYM-MISSING-OUTCOME", %{"reason" => "worker_error", "detail" => "missing outcome"}},
      {"issue-unknown-outcome", "SYM-UNKNOWN-OUTCOME", %{"outcome" => "unknown", "reason" => "worker_error", "detail" => "unknown outcome"}}
    ]

    Enum.each(outcomes, fn {issue_id, identifier, summary} ->
      put_persisted_issue(issue_id, identifier)
      put_running(pid, issue_id, identifier, run_id: "run-#{issue_id}")

      outcome = WorkerApiController.terminal_outcome("task.failed", summary)
      Orchestrator.worker_task_finished(issue_id, outcome, orchestrator)
    end)

    state = :sys.get_state(pid)

    assert state.failure_counts == %{
             "issue-missing-outcome" => 1,
             "issue-unknown-outcome" => 1
           }

    assert state.retry_attempts["issue-missing-outcome"].failure_count == 1
    assert state.retry_attempts["issue-unknown-outcome"].failure_count == 1
  end

  test "arbitrary agent update errors use the same retry budget without a reason whitelist" do
    {_orchestrator, pid} = start_orchestrator(max_failure_retries: 1)
    issue_id = "issue-agent-handoff-error"
    identifier = "SYM-AGENT-HANDOFF-ERROR"
    run_id = "run-agent-handoff-error"
    put_persisted_issue(issue_id, identifier)
    put_running(pid, issue_id, identifier, run_id: run_id)
    result = {:error, {:implementation_handoff_failed, :pull_request_conflict}}

    send(
      pid,
      {:linear_task_update_result, issue_id, result, %{}, %{}, "Ready to Merge"}
    )

    state = :sys.get_state(pid)
    assert state.failure_counts == %{issue_id => 1}
    assert state.running == %{}
    assert state.blocked == %{}
    assert state.retry_attempts[issue_id].failure_count == 1
    assert state.retry_attempts[issue_id].error == "runtime_failure"
  end

  defp start_orchestrator(overrides \\ []) do
    write_workflow_file!(Workflow.workflow_file_path(), overrides)
    name = Module.concat(__MODULE__, "Orchestrator#{System.unique_integer([:positive])}")
    {:ok, pid} = Orchestrator.start_link(name: name)

    on_exit(fn ->
      if Process.alive?(pid), do: Process.exit(pid, :normal)
    end)

    {name, pid}
  end

  defp setup_multi_project_without_default do
    {:ok, loaded} = Workflow.load()
    raw = Workflow.to_markdown(ProjectAuthority.strip(loaded.config), loaded.prompt)
    {:ok, project_a} = FakePersistence.default_project()

    FakePersistence.put_default_project_attrs!(%{
      linear_project_slug: "linear-a",
      repository_url: "git@example.test:a.git"
    })

    {:ok, _project_a_workflow} = FakePersistence.import_package(project_a, raw, "test")

    {:ok, project_b} =
      FakePersistence.create_project(%{
        name: "Project B",
        slug: "project-b",
        linear_project_slug: "linear-b",
        repository_url: "git@example.test:b.git",
        enabled: true
      })

    {:ok, _project_b_workflow} = FakePersistence.import_package(project_b, raw, "test")
    assert :ok = WorkflowStore.force_reload()
    assert MapSet.new(Enum.map(WorkflowStore.list_enabled(), & &1.project_id)) == MapSet.new([project_a.id, project_b.id])
    {project_a, project_b}
  end

  defp put_persisted_issue(issue_id, identifier) do
    current = FakePersistence.list_analytics_issues()

    FakePersistence.put_issues([
      %{
        identifier: identifier,
        tracker_issue_id: issue_id,
        snapshot: %{"state" => "Ready"},
        blocking_decision: nil,
        no_progress_streak: 0
      }
      | current
    ])
  end

  defp put_running(pid, issue_id, identifier, opts) do
    issue = %Issue{
      id: issue_id,
      identifier: identifier,
      title: "Worker terminal outcome",
      state: "In Progress"
    }

    project_id = Keyword.get(opts, :project_id) || current_project_id()

    entry = %Orchestrator.RunningIssue{
      pid: self(),
      ref: make_ref(),
      run_id: Keyword.fetch!(opts, :run_id),
      identifier: identifier,
      issue: issue,
      project_id: project_id,
      session_id: "worker-session",
      admission: %{workspace_authority: {:http_worker, "worker", "worker-session"}},
      retry_attempt: Keyword.get(opts, :retry_attempt, 0),
      started_at: DateTime.utc_now()
    }

    :sys.replace_state(pid, fn state ->
      %{
        state
        | running: Map.put(state.running, issue_id, entry),
          claimed: MapSet.put(state.claimed, issue_id)
      }
    end)
  end

  defp current_project_id do
    {:ok, %{project_id: project_id}} = WorkflowStore.current()
    project_id
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:symphony_elixir, key)
  defp restore_app_env(key, value), do: Application.put_env(:symphony_elixir, key, value)
end
