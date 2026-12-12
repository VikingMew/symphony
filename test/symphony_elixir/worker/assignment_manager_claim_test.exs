defmodule SymphonyElixir.Worker.AssignmentManagerClaimTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias SymphonyElixir.{Config, EnvironmentFailureCircuit, Orchestrator, Workflow}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.MergeConflictReconciler
  alias SymphonyElixir.TestSupport.FakePersistence
  alias SymphonyElixir.Worker.{AssignmentManager, ExecutionPayload, Executor, Payload, Runtime}
  alias SymphonyElixirWeb.WorkerApiController

  defmodule Tracker do
    use Agent

    def start_link(_opts),
      do:
        (
          {:ok, workflow} = Workflow.load_example_package()

          Agent.start_link(
            fn ->
              %{
                issue: %Issue{
                  id: "claim-issue",
                  identifier: "SYM-CLAIM",
                  title: "Claim",
                  description: "Work",
                  priority: 1,
                  state: "Ready",
                  project_slug: get_in(workflow.config, ["tracker", "project_slug"]),
                  blocked_by: [],
                  labels: [],
                  assigned_to_worker: true
                },
                updates: 0,
                mode: :normal
              }
            end,
            name: __MODULE__
          )
        )

    def set_mode(mode), do: Agent.update(__MODULE__, &%{&1 | mode: mode})
    def put_issue(issue), do: Agent.update(__MODULE__, &%{&1 | issue: issue})
    def updates, do: Agent.get(__MODULE__, & &1.updates)
    def fetch_candidate_issues, do: {:ok, [Agent.get(__MODULE__, & &1.issue)]}
    def fetch_issue_states_by_ids(_ids), do: fetch_candidate_issues()
    def fetch_issues_by_states(_states), do: {:ok, []}

    def update_issue_state(_id, target) do
      mode = Agent.get_and_update(__MODULE__, fn data -> {data.mode, %{data | issue: %{data.issue | state: target}, updates: data.updates + 1, mode: :normal}} end)

      case mode do
        :normal -> :ok
        :lost_reply -> exit(:lost_linear_reply)
      end
    end
  end

  defmodule Workflows do
    def list_enabled do
      case Application.get_env(:symphony_elixir, :claim_test_workflows) do
        workflows when is_list(workflows) -> workflows
        nil -> default_workflow()
      end
    end

    defp default_workflow do
      {:ok, loaded} = Workflow.load_example_package()

      config =
        case Application.get_env(:symphony_elixir, :claim_test_fallback_project_slug) do
          nil -> loaded.config
          slug -> Map.put(loaded.config, "dispatch_scope", %{"fallback_project_slug" => slug})
        end

      [%{loaded | config: config} |> Map.put(:project_id, "fake-project-id") |> Map.put(:project_slug, "fallback-project")]
    end
  end

  defmodule Persistence do
    defdelegate worker_heartbeat_interval_seconds(), to: FakePersistence
    defdelegate worker_lease_duration_seconds(), to: FakePersistence
    defdelegate worker_session_identity(worker, session), to: FakePersistence

    def get_issue_by_identifier(identifier) do
      if hook = Application.get_env(:symphony_elixir, :claim_test_history_hook), do: hook.()
      FakePersistence.get_issue_by_identifier(identifier)
    end

    defdelegate list_runs_for_issue(identifier, opts), to: FakePersistence
    defdelegate get_run(id), to: FakePersistence
    defdelegate get_event(id), to: FakePersistence
    defdelegate list_events(opts), to: FakePersistence
    defdelegate worker_event_transaction(fun), to: FakePersistence
    defdelegate repo_available?(), to: FakePersistence
    defdelegate update_run(run, attrs), to: FakePersistence
    defdelegate finish_run(id, status, attrs), to: FakePersistence
    defdelegate upsert_issue(attrs), to: FakePersistence

    def record_event(attrs) do
      result = FakePersistence.record_event(attrs)
      if Application.get_env(:symphony_elixir, :claim_test_lost_event_reply), do: exit(:lost_event_reply)
      result
    end

    def admit_issue_run(issue, run, opts) do
      result = FakePersistence.admit_issue_run(issue, run, opts)
      if Application.get_env(:symphony_elixir, :claim_test_lost_run_reply), do: exit(:lost_run_reply)
      result
    end
  end

  setup do
    previous = Application.get_env(:symphony_elixir, :execution_mode)
    Application.put_env(:symphony_elixir, :execution_mode, :worker)
    FakePersistence.reset!()
    start_supervised!(Tracker)
    circuit = start_supervised!({EnvironmentFailureCircuit, name: nil})
    {:ok, registration} = FakePersistence.register_worker(%{"worker_name" => "claim-test", "total_slots" => 1})

    now = DateTime.utc_now()

    manager =
      start_supervised!(
        {AssignmentManager,
         now: fn -> now end, name: nil, tracker: Tracker, persistence: Persistence, workflows: Workflows, failure_circuit: circuit, orchestrator: self(), reconcile_interval_ms: :timer.hours(1)}
      )

    :ok = AssignmentManager.observe_session(registration.worker, registration.session, manager)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :fake_admit_run_hook)
      Application.delete_env(:symphony_elixir, :claim_test_lost_run_reply)
      Application.delete_env(:symphony_elixir, :claim_test_lost_event_reply)
      Application.delete_env(:symphony_elixir, :claim_test_history_hook)
      Application.delete_env(:symphony_elixir, :claim_test_fallback_project_slug)
      Application.delete_env(:symphony_elixir, :claim_test_workflows)

      if previous do
        Application.put_env(:symphony_elixir, :execution_mode, previous)
      else
        Application.delete_env(:symphony_elixir, :execution_mode)
      end
    end)

    %{manager: manager, worker: registration.worker, session: registration.session, now: now, circuit: circuit}
  end

  test "preparation deadline cannot kill a commit or consume its lease", context do
    owner = self()

    Application.put_env(:symphony_elixir, :fake_admit_run_hook, fn ->
      send(owner, {:commit_waiting, self()})
      receive do: (:release -> :ok)
    end)

    task = Task.async(fn -> claim(context) end)
    assert_receive {:commit_waiting, commit}, 2_000
    %{claim_task: job} = :sys.get_state(context.manager)
    assert job.phase == :commit
    send(context.manager, {:claim_timeout, job.claim_id})
    assert AssignmentManager.current_assignment(context.manager) == nil
    assert Process.alive?(commit)
    assert {:ok, %{commands: [], lease_renewals: []}} = AssignmentManager.heartbeat(context.worker.id, context.session.id, %{"active_leases" => []}, context.manager)
    send(commit, :release)
    assert {:ok, assignment} = Task.await(task)
    assert assignment.expires_at == DateTime.add(context.now, FakePersistence.worker_lease_duration_seconds(), :second)
    assert_single_assignment(context, assignment)
  end

  @tag timeout: 15_000
  test "HTTP caller timeout retains the commit and retry recovers the published assignment", context do
    owner = self()

    Application.put_env(:symphony_elixir, :fake_admit_run_hook, fn ->
      send(owner, {:commit_waiting, self()})
      receive do: (:release -> :ok)
    end)

    task = Task.async(fn -> claim(context) end)
    assert_receive {:commit_waiting, commit}, 2_000
    assert {:error, :claim_pending, 5} = Task.await(task, 7_000)
    assert Process.alive?(commit)
    assert {:ok, {:empty, 5}} = claim(context)
    send(commit, :release)
    assignment = await_assignment(context.manager)
    assert_single_assignment(context, assignment)
  end

  test "lost Linear update response recovers the same run without repeating the transition", context do
    Tracker.set_mode(:lost_reply)

    capture_log(fn ->
      assert {:error, :claim_pending, 30} = claim(context)
      [run] = FakePersistence.list_runs_for_issue("SYM-CLAIM")
      retry_commit(context.manager)
      assignment = await_assignment(context.manager)
      assert assignment.run_id == run.id
      assert Tracker.updates() == 1
      assert_single_assignment(context, assignment)
    end)
  end

  test "lost database commit response recovers the preallocated run identity", context do
    Application.put_env(:symphony_elixir, :claim_test_lost_run_reply, true)

    capture_log(fn ->
      assert {:error, :claim_pending, 30} = claim(context)
      [run] = FakePersistence.list_runs_for_issue("SYM-CLAIM")
      assert Ecto.UUID.cast(run.id) == {:ok, run.id}
      Application.delete_env(:symphony_elixir, :claim_test_lost_run_reply)
      retry_commit(context.manager)
      assignment = await_assignment(context.manager)
      assert assignment.run_id == run.id
      assert_single_assignment(context, assignment)
    end)
  end

  test "force stop reports an unresolved commit instead of falsely reporting no active work", context do
    Tracker.set_mode(:lost_reply)

    capture_log(fn ->
      assert {:error, :claim_pending, 30} = claim(context)

      assert %{status: "failed", cancelled: 0, failed: [%{reason: "claim_commit_pending"}]} =
               AssignmentManager.cancel_current("operator", context.manager)

      assert %{status: "no_active_assignment"} = AssignmentManager.cancel_current("operator", "other-project", context.manager)
      retry_commit(context.manager)
      assert_single_assignment(context, await_assignment(context.manager))
    end)
  end

  test "late results from cancelled preparation cannot publish work or crash its owner", context do
    owner = self()

    Application.put_env(:symphony_elixir, :claim_test_history_hook, fn ->
      send(owner, :history_waiting)
      receive do: (:release -> :ok)
    end)

    claimant = Task.async(fn -> claim(context) end)
    assert_receive :history_waiting, 2_000
    %{claim_task: job} = :sys.get_state(context.manager)
    assert %{status: "no_active_assignment"} = AssignmentManager.cancel_current("operator", context.manager)
    assert {:error, :claim_cancelled} = Task.await(claimant)
    send(context.manager, {job.ref, {:ok, %{}}})
    send(context.manager, {:DOWN, job.ref, :process, job.pid, :normal})
    assert AssignmentManager.current_assignment(context.manager) == nil
    assert Process.alive?(context.manager)
    assert FakePersistence.list_runs_for_issue("SYM-CLAIM") == []
  end

  test "database history timeout names the database stage and creates no run", context do
    :sys.replace_state(context.manager, &%{&1 | tracker_io_timeout_ms: 100})
    Application.put_env(:symphony_elixir, :claim_test_history_hook, fn -> receive do: (:release -> :ok) end)

    capture_log(fn ->
      assert {:error, {:claim_prepare_timeout, :candidate_history}, 30} = claim(context)
      assert FakePersistence.list_runs_for_issue("SYM-CLAIM") == []
      assert Tracker.updates() == 0
      assert :sys.get_state(context.manager).claim_task == nil
    end)
  end

  test "lost accepted-event response reuses the committed event", context do
    Application.put_env(:symphony_elixir, :claim_test_lost_event_reply, true)

    capture_log(fn ->
      assert {:error, :claim_pending, 30} = claim(context)
      [event] = FakePersistence.list_events(event_type: "task.accepted")
      Application.delete_env(:symphony_elixir, :claim_test_lost_event_reply)
      retry_commit(context.manager)
      assignment = await_assignment(context.manager)
      assert event.run_id == assignment.run_id
      assert FakePersistence.list_events(event_type: "task.accepted") == [event]
      assert_single_assignment(context, assignment)
    end)
  end

  test "stages distinguish tracker reads, history, and writes", context do
    log = capture_log(fn -> assert {:ok, _assignment} = claim(context) end)

    for stage <- ~w(candidate_fetch candidate_history issue_revalidation revalidation_history run_admission linear_transition accepted_event) do
      assert log =~ "stage=#{stage} status=completed elapsed_ms="
    end

    assert log =~ "phase=prepare"
    assert log =~ "phase=commit"
    assert log =~ "worker_session_id=#{context.session.id}"
  end

  test "null-project candidates without a fallback are typed rejections with no run", context do
    candidate = Tracker |> Agent.get(& &1.issue) |> Map.put(:project_slug, nil)
    Tracker.put_issue(candidate)

    log = capture_log(fn -> assert {:ok, {:empty, 5}} = claim(context) end)

    assert log =~ "event=admission_rejected"
    assert log =~ "issue_id=#{candidate.id}"
    assert log =~ "issue_identifier=#{candidate.identifier}"
    assert log =~ "context_source=nil"
    assert log =~ "reason=:missing_fallback_project"
    assert FakePersistence.list_runs_for_issue(candidate.identifier) == []
  end

  test "null-project candidates claim through the explicit fallback Symphony Project", context do
    Application.put_env(:symphony_elixir, :claim_test_fallback_project_slug, "fallback-project")
    candidate = Tracker |> Agent.get(& &1.issue) |> Map.put(:project_slug, nil)
    Tracker.put_issue(candidate)

    assert {:ok, assignment} = claim(context)
    assert assignment.project_id == "fake-project-id"
    persisted = FakePersistence.get_issue_by_identifier(candidate.identifier)
    assert persisted.snapshot["linear_project_slug"] == nil
    assert persisted.snapshot["symphony_project_slug"] == "fallback-project"
    assert persisted.snapshot["context_source"] == "fallback"
  end

  test "the query-state union cannot widen the resolved project's active-state admission", context do
    {:ok, loaded} = Workflow.load_example_package()

    workflows = [
      loaded |> Map.put(:project_id, "project-a") |> Map.put(:project_slug, "a") |> put_in([:config, "tracker", "project_slug"], "linear-a"),
      loaded |> Map.put(:project_id, "project-b") |> Map.put(:project_slug, "b") |> put_in([:config, "tracker"], %{"project_slug" => "linear-b", "active_states" => ["Todo"]})
    ]

    Application.put_env(:symphony_elixir, :claim_test_workflows, workflows)
    candidate = Tracker |> Agent.get(& &1.issue) |> Map.merge(%{project_slug: "linear-b", state: "Ready"})
    Tracker.put_issue(candidate)
    assert {:ok, {:empty, 5}} = claim(context)
    assert FakePersistence.list_runs_for_issue(candidate.identifier) == []

    Tracker.put_issue(%{candidate | state: "Todo"})
    assert {:ok, assignment} = claim(context)
    assert assignment.project_id == "project-b"
  end

  test "accepted claims persist the same project context in snapshot and event", context do
    assert {:ok, assignment} = claim(context)
    persisted = FakePersistence.get_issue_by_identifier("SYM-CLAIM")
    assert persisted.snapshot["symphony_project_slug"] == "fallback-project"
    assert persisted.snapshot["context_source"] == "linear_project"
    assert [%{payload: payload}] = FakePersistence.list_events(run_id: assignment.run_id, event_type: "task.accepted")
    assert payload["dispatch_context"]["symphony_project_id"] == "fake-project-id"
    assert payload["dispatch_context"]["context_source"] == "linear_project"
  end

  test "host-only claim persists matching run, assignment, and accepted-event evidence", context do
    issue =
      Tracker
      |> Agent.get(& &1.issue)
      |> Map.put(:labels, ["execution:host-only", "capability:gui-session"])

    Tracker.put_issue(issue)
    context = observe_host_session(context, ["gui-session"])

    assert {:ok, assignment} = claim(context)
    assert assignment.execution_surface == "host_probe"
    assert assignment.probe_id == "local-host"
    assert assignment.session_id == context.session.id
    assert assignment.required_capabilities == ["gui-session"]
    assert assignment.expires_at == DateTime.add(context.now, 30, :second)

    assert [run] = FakePersistence.list_runs_for_issue(issue.identifier)
    assert run.execution_requirement == "host_only"
    assert run.execution_surface == "host_probe"
    assert run.execution_evidence_recorded
    assert run.probe_id == "local-host"
    assert run.worker_session_id == context.session.id

    assert [%{run_id: run_id, payload: %{"correlation" => correlation, "execution" => execution}}] =
             FakePersistence.list_events(event_type: "task.accepted")

    assert run_id == run.id
    assert correlation == assignment.correlation

    assert execution == %{
             execution_requirement: "host_only",
             required_capabilities: ["gui-session"],
             execution_surface: "host_probe",
             execution_evidence_recorded: true,
             probe_id: "local-host",
             worker_session_id: context.session.id
           }
  end

  test "authenticated host-probe registration claims one issue without starting a runtime", context do
    workflow =
      Workflows.list_enabled()
      |> hd()
      |> Map.update!(:config, &Map.put(&1, "host_probe", %{"enabled" => true, "auth_token" => "panel-secret"}))

    Application.put_env(:symphony_elixir, :claim_test_workflows, [workflow])

    issue =
      Tracker
      |> Agent.get(& &1.issue)
      |> Map.put(:labels, ["execution:host-only", "capability:gui-session"])

    Tracker.put_issue(issue)

    {manager, previous_manager_state} =
      case Process.whereis(AssignmentManager) do
        nil ->
          manager =
            start_supervised!(%{
              id: :host_control_plane_manager,
              start:
                {AssignmentManager, :start_link,
                 [
                   [
                     name: AssignmentManager,
                     tracker: Tracker,
                     persistence: FakePersistence,
                     workflows: Workflows,
                     failure_circuit: context.circuit,
                     orchestrator: Orchestrator,
                     now: fn -> context.now end,
                     reconcile_interval_ms: :timer.hours(1)
                   ]
                 ]}
            })

          {manager, nil}

        manager ->
          {manager, :sys.get_state(manager)}
      end

    :sys.replace_state(manager, fn state ->
      %{
        state
        | assignment: nil,
          tracker: Tracker,
          persistence: FakePersistence,
          workflows: Workflows,
          failure_circuit: context.circuit,
          orchestrator: Orchestrator,
          now: fn -> context.now end,
          claim_task: nil,
          reconcile_task: nil,
          event_task: nil,
          empty_claim_streak: 0,
          tracker_error_streak: 0,
          liveness: %{}
      }
    end)

    :sys.replace_state(Orchestrator, &%{&1 | listening_mode: :listening_all})

    on_exit(fn ->
      if previous_manager_state,
        do: :sys.replace_state(manager, fn _state -> previous_manager_state end)

      :sys.replace_state(Orchestrator, &%{&1 | listening_mode: :not_listening})
    end)

    registration_conn =
      Config.with_workflow_context(workflow, fn ->
        conn =
          :post
          |> Plug.Test.conn("/register")
          |> Plug.Conn.put_req_header("authorization", "Bearer panel-secret")

        WorkerApiController.register(conn, %{
          "execution_surface" => "host_probe",
          "probe_id" => "local-host",
          "worker_name" => "local-host",
          "protocol_version" => "worker-api-v1",
          "total_slots" => 1,
          "capabilities" => %{"values" => ["gui-session"]}
        })
      end)

    assert registration_conn.status == 200
    registration = Jason.decode!(registration_conn.resp_body)

    identity = %{
      "worker_id" => registration["worker_id"],
      "session_id" => registration["session_id"],
      "protocol_version" => "worker-api-v1",
      "execution_surface" => "host_probe",
      "probe_id" => "local-host",
      "capability_digest" => registration["capability_digest"],
      "available_slots" => 1
    }

    claim_conn =
      Config.with_workflow_context(workflow, fn ->
        conn =
          :post
          |> Plug.Test.conn("/claim")
          |> Plug.Conn.put_req_header("authorization", "Bearer panel-secret")

        WorkerApiController.claim(conn, identity)
      end)

    assert claim_conn.status == 200
    assignment = Jason.decode!(claim_conn.resp_body)
    assert assignment["execution_surface"] == "host_probe"
    assert assignment["probe_id"] == "local-host"
    assert assignment["worker_session_id"] == registration["session_id"]
    assert assignment["required_capabilities"] == ["gui-session"]

    assert [run] = FakePersistence.list_runs_for_issue(issue.identifier)
    assert run.execution_requirement == "host_only"
    assert run.execution_surface == "host_probe"
    assert run.probe_id == "local-host"
    assert run.worker_session_id == registration["session_id"]

    assert [%{run_id: run_id, payload: payload}] = FakePersistence.list_events(event_type: "task.accepted")
    assert run_id == run.id
    assert payload["correlation"] == assignment["correlation"]
    assert payload["execution"].required_capabilities == ["gui-session"]
    assert FakePersistence.list_events(event_type: "task.completed") == []
    assert FakePersistence.list_events(event_type: "task.failed") == []
  end

  test "execution-surface and capability rejection creates no admission side effects", context do
    host_only = Tracker |> Agent.get(& &1.issue) |> Map.put(:labels, ["execution:host-only"])
    Tracker.put_issue(host_only)
    assert {:ok, {:empty, _seconds}} = claim(context)
    assert_no_claim_side_effects(host_only.identifier)

    assert FakePersistence.get_issue_by_identifier(host_only.identifier).snapshot["routing_reason"] ==
             "no_online_eligible_probe"

    unmarked = %{host_only | labels: []}
    Tracker.put_issue(unmarked)
    host_context = observe_host_session(context, [])
    assert {:ok, {:empty, _seconds}} = claim(host_context)
    assert_no_claim_side_effects(unmarked.identifier)

    assert FakePersistence.get_issue_by_identifier(unmarked.identifier).snapshot["routing_status"] ==
             "eligible_default"

    capability_issue = %{host_only | labels: ["execution:host-only", "capability:gui-session"]}
    Tracker.put_issue(capability_issue)
    assert {:ok, {:empty, _seconds}} = claim(host_context)
    assert_no_claim_side_effects(capability_issue.identifier)

    persisted = FakePersistence.get_issue_by_identifier(capability_issue.identifier)
    assert persisted.snapshot["routing_status"] == "waiting_for_probe"
    assert persisted.snapshot["routing_reason"] == "capability_mismatch"
    assert persisted.snapshot["eligible_probe_count"] == 0
  end

  test "host session freshness uses its frozen five-second heartbeat", context do
    host_context = observe_host_session(context, [])
    assert AssignmentManager.available_worker_slots(context.manager) == 2

    key = {host_context.worker.id, host_context.session.id}

    :sys.replace_state(context.manager, fn state ->
      put_in(state.liveness[key].last_seen_at, DateTime.add(context.now, -16, :second))
    end)

    assert AssignmentManager.available_worker_slots(context.manager) == 1
  end

  test "active assignment profile controls validation failure without discarding evidence", context do
    manager =
      start_supervised!(%{
        id: :profile_terminal_manager,
        start:
          {AssignmentManager, :start_link,
           [
             [
               name: nil,
               tracker: Tracker,
               persistence: FakePersistence,
               workflows: Workflows,
               failure_circuit: context.circuit,
               orchestrator: self(),
               now: fn -> context.now end,
               reconcile_interval_ms: :timer.hours(1)
             ]
           ]}
      })

    :ok = AssignmentManager.observe_session(context.worker, context.session, manager)
    context = %{context | manager: manager}
    terminal_summary = validation_failure_summary()
    issue = Tracker |> Agent.get(& &1.issue) |> Map.put(:state, "Todo")
    Tracker.put_issue(issue)
    assert {:ok, refinement} = claim(context)

    assert {:ok, refinement_event} = record_validation_failure(context, refinement, terminal_summary)
    refinement_run = FakePersistence.get_run(refinement.run_id)
    assert refinement_run.status == "completed"
    assert refinement_run.failure_reason == nil
    assert refinement_run.failure_evidence == nil
    assert refinement_run.execution_summary == terminal_summary
    assert refinement_event.payload["summary"] == terminal_summary
    assert refinement_event.payload["failure_reason"] == nil

    assert [%{payload: %{"failure_reason" => nil, "failure_evidence" => nil}}] =
             FakePersistence.list_events(run_id: refinement.run_id, event_type: "run.completed")

    implementation_issue = %{issue | id: "implementation-issue", identifier: "SYM-IMPLEMENTATION", state: "Ready"}
    Tracker.put_issue(implementation_issue)
    assert {:ok, implementation} = claim(context)

    assert {:ok, implementation_event} = record_validation_failure(context, implementation, terminal_summary)
    implementation_run = FakePersistence.get_run(implementation.run_id)
    assert implementation_run.status == "failed"
    assert implementation_run.failure_reason == "validation_failed"
    assert implementation_run.execution_summary == terminal_summary
    assert implementation_event.payload["summary"] == terminal_summary
    assert implementation_event.payload["failure_reason"] == "validation_failed"

    assert [%{payload: implementation_run_event}] =
             FakePersistence.list_events(run_id: implementation.run_id, event_type: "run.failed")

    assert implementation_run_event["failure_reason"] == "validation_failed"
    assert implementation_run_event["failure_evidence"] == implementation_run.failure_evidence
  end

  @pr %{head: "feature", base: "main", repository: "openai/symphony", url: "https://github.com/openai/symphony/pull/17", conflicting: true}

  describe "conflict recovery" do
    @describetag :tmp_dir
    @describetag :recovery
    setup context do
      previous = Application.get_env(:symphony_elixir, :persistence_module)
      Application.put_env(:symphony_elixir, :persistence_module, FakePersistence)

      on_exit(fn ->
        if previous do
          Application.put_env(:symphony_elixir, :persistence_module, previous)
        else
          Application.delete_env(:symphony_elixir, :persistence_module)
        end
      end)

      issue = Agent.get(Tracker, &%{&1.issue | state: "Ready to Merge", branch_name: @pr.head})
      Tracker.put_issue(issue)
      FakePersistence.put_issues([%{id: "record", project_id: "fake-project-id", identifier: issue.identifier, blocking_decision: nil, state: issue.state}])

      {:ok, _} =
        FakePersistence.record_event(%{
          event_type: "run.phase",
          run_id: "prior",
          issue_identifier: issue.identifier,
          payload: %{"phase" => "implementation_handoff", "status" => "completed", "url" => @pr.url, "head" => @pr.head, "base" => @pr.base, "repository" => @pr.repository}
        })

      assert :requeued = reconcile_conflict(issue)
      assert :stale = reconcile_conflict(issue)
      assert {:ok, assignment} = claim(context)
      assert assignment.issue.state == "In Progress"
      assert Tracker.updates() == 2
      assert %{"url" => url, "base" => "main", "head" => "feature", "handoff_run_id" => "prior"} = assignment.payload["handoff"]["recovery"]
      assert url == @pr.url
      remote = conflicting_repository(context.tmp_dir)

      config = %SymphonyElixir.Worker.Config{
        panel_url: "http://panel.test",
        registration_token: "test",
        worker_name: "test",
        workspace_root: Path.join(context.tmp_dir, "leases"),
        cache_root: Path.join(context.tmp_dir, "cache"),
        log_root: Path.join(context.tmp_dir, "logs")
      }

      execution =
        assignment.payload
        |> ExecutionPayload.from_task_payload()
        |> Map.merge(%{
          "repository" => "file://" <> remote,
          "hooks" => [],
          "checkout_depth" => 1,
          "required_gates" => [%{"command" => "git merge-base --is-ancestor origin/main HEAD && grep -qx combined shared.txt", "timeout_seconds" => 10, "name" => "history"}]
        })

      %{assignment: assignment, config: config, remote: remote, claim: Map.put(assignment.correlation, "execution", execution)}
    end

    test "starts from the task head, rebases, pushes and completes the same PR", context do
      {:ok, ordinary} = context.claim["execution"] |> update_in(["handoff"], &Map.delete(&1, "recovery")) |> Payload.parse()

      assert {:error, {:source_preparation_failed, :task_branch_merge_failed, _}} =
               Executor.prepare(ordinary, Path.join(context.tmp_dir, "ordinary"), fn _, _ -> :ok end)

      result = execute_recovery(context, :success)
      assert result.validation.overall_status == :passed
      assert result.status == :completed
      assert git(context.remote, ~w(merge-base --is-ancestor main feature)) == ""
      assert git(context.remote, ~w(show feature:shared.txt)) == "combined"
      assert {:ok, [issue]} = Tracker.fetch_candidate_issues()
      assert issue.state == "Ready to Merge"
      assert [%{run_id: run_id, payload: payload} | _] = FakePersistence.list_events(event_type: "run.phase")
      assert run_id == context.assignment.run_id
      assert payload["url"] == @pr.url
      assert :stale = reconcile_conflict(issue)
      assert [%{payload: %{"count" => 1}}] = FakePersistence.list_events(event_type: "issue.merge_conflict_requeued")
    end

    for {scenario, reason} <- [ambiguous: "semantic_conflict", gate: "non_zero", delivery: "handoff_failed", missing: "handoff_failed"] do
      test "blocks #{scenario} with typed evidence and no redispatch", context do
        assert %{status: :blocked} = execute_recovery(context, unquote(scenario))
        run = FakePersistence.get_run(context.assignment.run_id)
        assert run.status == "blocked"
        assert run.failure_evidence["reason"] == unquote(reason)
        assert_receive {:"$gen_cast", {:worker_task_finished, "claim-issue", {:blocked, failure}}}
        assert failure.evidence == run.failure_evidence
        assert :stale = reconcile_conflict(context.assignment.issue)
        assert {:ok, {:empty, 5}} = claim(context)
      end
    end
  end

  defp reconcile_conflict(issue) do
    MergeConflictReconciler.reconcile(issue, %{repository_url: "https://github.com/openai/symphony", default_branch: @pr.base},
      mergeability: fn _, _, _ -> {:ok, @pr} end,
      issue_state_fetcher: &Tracker.fetch_issue_states_by_ids/1,
      update_state: &Tracker.update_issue_state/2
    )
  end

  defp conflicting_repository(root) do
    remote = Path.join(root, "remote")
    git(root, ~w(init -b main remote))
    commit_file(remote, "initial")
    git(remote, ~w(checkout -b feature))
    commit_file(remote, "task")
    git(remote, ~w(checkout main))
    commit_file(remote, "base")
    remote
  end

  defp commit_file(root, content) do
    File.write!(Path.join(root, "shared.txt"), content)
    git(root, ~w(add shared.txt))
    git(root, ["commit", "-m", content])
  end

  defp git(root, args) do
    {output, code} = System.cmd("git", ~w(-c user.name=Test -c user.email=test@example.test) ++ args, cd: root, stderr_to_stdout: true)
    assert code == 0, output
    String.trim(output)
  end

  defp execute_recovery(context, scenario) do
    launch = fn _, _, payload, workspace, _ ->
      assert payload.codex.prompt =~ @pr.url
      assert payload.codex.prompt =~ "rebase this branch onto the latest origin/main"
      assert payload.codex.prompt =~ ~s(Local conflict paths: ["shared.txt"])
      assert git(workspace, ~w(branch --show-current)) == @pr.head
      assert git(workspace, ~w(show HEAD:shared.txt)) == "task"
      assert {_, 1} = System.cmd("git", ~w(rebase origin/main), cd: workspace, stderr_to_stdout: true)
      handoff = resolve_rebase(workspace, scenario)
      %{status: :passed, duration_ms: 1, handoff: handoff}
    end

    deliver = fn _, _, _, codex ->
      if scenario == :delivery do
        {:error, {:handoff_failed, :unavailable}}
      else
        :ok = Tracker.update_issue_state(context.assignment.issue.id, "Ready to Merge")
        {:ok, Map.put(codex.handoff, "linear_state", "Ready to Merge")}
      end
    end

    result = Executor.execute_with_delivery(context.config, context.claim, fn _, _ -> :ok end, launch, deliver)
    summary = Runtime.host_terminal_summary(result, context.config, context.claim)
    type = if result.status == :completed, do: "task.completed", else: "task.failed"
    assert {:ok, _} = AssignmentManager.record_event(context.worker.id, context.session.id, context.assignment.id, type, %{"summary" => summary}, context.manager)
    result
  end

  defp resolve_rebase(_workspace, :ambiguous), do: nil

  defp resolve_rebase(workspace, scenario) do
    File.write!(Path.join(workspace, "shared.txt"), if(scenario == :gate, do: "invalid", else: "combined"))
    git(workspace, ~w(add shared.txt))
    git(workspace, ~w(-c core.editor=true rebase --continue))
    head = git(workspace, ~w(rev-parse origin/feature))
    git(workspace, ["push", "--force-with-lease=feature:#{head}", "origin", "feature"])
    if scenario != :missing, do: %{"branch" => @pr.head, "commit" => git(workspace, ~w(rev-parse HEAD)), "pr_url" => @pr.url}
  end

  defp claim(context) do
    AssignmentManager.claim_with_policy(context.worker.id, context.session.id, %{"available_slots" => 1}, :listening_all, 1, context.manager)
  end

  defp observe_host_session(context, capabilities) do
    session = %{
      context.session
      | id: "host-session-#{System.unique_integer([:positive])}",
        execution_surface: "host_probe",
        probe_id: "local-host",
        capabilities: %{"values" => capabilities},
        capability_digest: SymphonyElixir.ExecutionRequirement.capability_digest(capabilities),
        heartbeat_interval_seconds: 5,
        lease_duration_seconds: 30
    }

    :ok = AssignmentManager.observe_session(context.worker, session, context.manager)
    %{context | session: session}
  end

  defp assert_no_claim_side_effects(identifier) do
    assert FakePersistence.list_runs_for_issue(identifier) == []
    assert FakePersistence.list_events(event_type: "task.accepted") == []
    assert Tracker.updates() == 0
  end

  defp record_validation_failure(context, assignment, summary) do
    AssignmentManager.record_event(
      context.worker.id,
      context.session.id,
      assignment.id,
      "task.failed",
      %{"correlation" => assignment.correlation, "summary" => summary},
      context.manager
    )
  end

  defp validation_failure_summary do
    %{
      "phase" => "validation",
      "outcome" => "failed",
      "reason" => "non_zero",
      "occurred_at" => "2026-09-06T10:00:00Z",
      "source_revision" => "abc123",
      "runtime" => %{"image_tag" => "worker:test", "worker_source_revision" => "abc123"},
      "validation_status" => "failed",
      "gates" => [
        %{
          "name" => "unit",
          "status" => "failed",
          "exit_code" => 1,
          "duration_ms" => 10,
          "timeout_ms" => 1_800_000,
          "failure_detail" => "assertion failed"
        }
      ]
    }
  end

  defp retry_commit(manager) do
    %{claim_task: task} = :sys.get_state(manager)
    send(manager, {:retry_claim_commit, task.ref})
  end

  defp await_assignment(manager, attempts \\ 100)
  defp await_assignment(_manager, 0), do: flunk("claim did not publish an assignment")

  defp await_assignment(manager, attempts) do
    case AssignmentManager.current_assignment(manager) do
      nil ->
        Process.sleep(10)
        await_assignment(manager, attempts - 1)

      assignment ->
        assignment
    end
  end

  defp assert_single_assignment(context, assignment) do
    assert {:ok, ^assignment} = claim(context)
    assert [%{id: run_id}] = FakePersistence.list_runs_for_issue("SYM-CLAIM")
    assert run_id == assignment.run_id
    assert [%{run_id: ^run_id}] = FakePersistence.list_events(event_type: "task.accepted")
  end
end
