defmodule SymphonyElixir.Persistence do
  @moduledoc """
  PostgreSQL persistence context for Symphony configuration and runtime history.
  """

  import Ecto.Query

  alias SymphonyElixir.Config.WorkflowScopes
  alias SymphonyElixir.{PersistenceProvider, Repo, RoutingProjection, RunFailure, RunLifecycle, Workflow}
  alias SymphonyElixir.PRReview.Store, as: ReviewStore
  alias SymphonyElixir.WorkflowStore, as: RuntimeWorkflowStore

  alias SymphonyElixir.Persistence.{
    EventRecord,
    IssueRecord,
    Project,
    ReviewJob,
    RunRecord,
    User,
    WorkerRegistry,
    WorkflowRecord,
    WorkflowStore,
    WorkspaceRecord
  }

  @spec repo_available?() :: boolean()
  def repo_available?, do: Process.whereis(Repo) != nil

  defp required_project_id(attrs) do
    case Map.get(attrs, :project_id) do
      project_id when is_binary(project_id) and project_id != "" -> {:ok, project_id}
      _missing -> {:error, :project_id_required}
    end
  end

  @type read_error :: :repo_unavailable | {:query_failed, term()}

  @spec default_project() ::
          {:ok, Project.t()} | {:error, Ecto.Changeset.t() | :not_found | :repo_unavailable}
  defdelegate default_project(), to: WorkflowStore

  @spec list_projects() :: [Project.t()] | {:error, read_error()}
  def list_projects, do: read(fn -> WorkflowStore.list_projects() end)

  @spec create_project(map()) ::
          {:ok, Project.t()}
          | {:error,
             Ecto.Changeset.t()
             | :repo_unavailable
             | {:runtime_publication_failed, Project.t(), term()}}
  def create_project(attrs) do
    attrs
    |> WorkflowStore.create_project()
    |> publish_runtime_snapshot()
  end

  @spec update_project(Project.t() | String.t(), map()) ::
          {:ok, Project.t()}
          | {:error,
             Ecto.Changeset.t()
             | :not_found
             | :repo_unavailable
             | {:runtime_publication_failed, Project.t(), term()}}
  def update_project(project_or_id, attrs) do
    project_or_id
    |> WorkflowStore.update_project(attrs)
    |> publish_runtime_snapshot()
  end

  @spec save_project_settings(String.t() | nil, map(), String.t()) ::
          {:ok, %{project: Project.t(), workflow: WorkflowRecord.t()}}
          | {:error,
             term()
             | {:runtime_publication_failed, %{project: Project.t(), workflow: WorkflowRecord.t()}, term()}}
  def save_project_settings(project_id, attrs, raw_workflow_md) do
    project_id
    |> WorkflowStore.save_project_settings(attrs, raw_workflow_md)
    |> publish_runtime_snapshot()
  end

  @spec delete_project(Project.t() | String.t()) ::
          {:ok, Project.t()}
          | {:error,
             Ecto.Changeset.t()
             | :not_found
             | :repo_unavailable
             | {:runtime_publication_failed, Project.t(), term()}}
  def delete_project(%Project{id: id}), do: delete_project(id)

  def delete_project(id) when is_binary(id) do
    with true <- repo_available?() || {:error, :repo_unavailable},
         %Project{} = project <- Repo.get(Project, id) || {:error, :not_found} do
      Repo.transaction(fn -> delete_project!(project) end)
      |> publish_runtime_snapshot()
    end
  end

  @spec import_workflow(Project.t(), String.t(), String.t()) ::
          {:ok, WorkflowRecord.t()}
          | {:error, term() | {:runtime_publication_failed, WorkflowRecord.t(), term()}}
  def import_workflow(project, raw_workflow_md, source \\ "import") do
    project
    |> WorkflowStore.import_workflow(raw_workflow_md, source)
    |> publish_runtime_snapshot()
  end

  @spec import_package(Project.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term() | {:runtime_publication_failed, map(), term()}}
  def import_package(project, raw_workflow_md, source \\ "import") do
    project
    |> WorkflowStore.import_package(raw_workflow_md, source)
    |> publish_runtime_snapshot()
  end

  @spec put_instance_workflow(map(), String.t()) ::
          {:ok, WorkflowScopes.instance_workflow()}
          | {:error, term() | {:runtime_publication_failed, WorkflowScopes.instance_workflow(), term()}}
  def put_instance_workflow(config, prompt_body) do
    config
    |> WorkflowStore.put_instance_workflow(prompt_body)
    |> publish_runtime_snapshot()
  end

  @spec instance_workflow() :: WorkflowScopes.instance_workflow() | nil | {:error, :repo_unavailable}
  defdelegate instance_workflow(), to: WorkflowStore

  @spec legacy_instance_workflow_status() ::
          {:ok, SymphonyElixir.Config.LegacyWorkflowConvergence.status()} | {:error, term()}
  defdelegate legacy_instance_workflow_status(), to: WorkflowStore

  @spec reconcile_legacy_instance_workflow(String.t()) ::
          {:ok, WorkflowStore.legacy_reconciliation_result()}
          | {:error,
             WorkflowStore.legacy_reconciliation_error()
             | {:runtime_publication_failed, WorkflowStore.legacy_reconciliation_result(), term()}}
  def reconcile_legacy_instance_workflow(project_slug) when is_binary(project_slug) do
    project_slug
    |> WorkflowStore.reconcile_legacy_instance_workflow()
    |> publish_runtime_snapshot()
  end

  @spec current_workflow() :: WorkflowRecord.t() | nil | {:error, WorkflowStore.current_workflow_error()}
  defdelegate current_workflow(), to: WorkflowStore

  @spec current_workflow(Project.t() | nil) ::
          WorkflowRecord.t() | nil | {:error, WorkflowStore.current_workflow_error()}
  defdelegate current_workflow(project), to: WorkflowStore

  @spec workflow_to_loaded(WorkflowScopes.instance_workflow(), WorkflowRecord.t()) ::
          {:ok, Workflow.loaded_workflow()} | {:error, term()}
  defdelegate workflow_to_loaded(instance, workflow), to: WorkflowStore

  @spec export_workflow(WorkflowRecord.t()) :: {:ok, String.t()} | {:error, term()}
  defdelegate export_workflow(workflow), to: WorkflowStore

  @spec export_package(WorkflowScopes.instance_workflow(), WorkflowRecord.t()) ::
          {:ok, String.t()} | {:error, term()}
  defdelegate export_package(instance, workflow), to: WorkflowStore

  defp delete_project!(project) do
    Repo.update_all(from(run in RunRecord, where: run.project_id == ^project.id),
      set: [project_id: nil]
    )

    Repo.update_all(from(issue in IssueRecord, where: issue.project_id == ^project.id),
      set: [project_id: nil]
    )

    case Repo.delete(project) do
      {:ok, deleted_project} -> deleted_project
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @spec upsert_issue(map()) :: {:ok, IssueRecord.t()} | {:error, term()}
  def upsert_issue(attrs) do
    with {:ok, _project_id} <- required_project_id(attrs),
         true <- repo_available?() || {:error, :repo_unavailable} do
      identifier = Map.fetch!(attrs, :identifier)
      existing = Repo.get_by(IssueRecord, project_id: attrs.project_id, identifier: identifier)
      attrs = preserve_routing_since(existing, attrs)
      (existing || %IssueRecord{}) |> IssueRecord.changeset(attrs) |> Repo.insert_or_update()
    end
  end

  @spec create_run(map()) :: {:ok, RunRecord.t()} | {:error, term()}
  def create_run(attrs) do
    with {:ok, _project_id} <- required_project_id(attrs),
         true <- repo_available?() || {:error, :repo_unavailable} do
      attrs =
        attrs
        |> Map.put_new(:status, "running")
        |> Map.put_new(:started_at, DateTime.utc_now())

      %RunRecord{} |> RunRecord.changeset(attrs) |> Repo.insert()
    end
  end

  @spec admit_issue_run(map(), map(), keyword()) ::
          {:ok, %{issue: IssueRecord.t(), run: RunRecord.t(), replaced_run: RunRecord.t() | nil}}
          | {:error, term()}
  def admit_issue_run(issue_attrs, run_attrs, opts \\ [])
      when is_map(issue_attrs) and is_map(run_attrs) do
    with {:ok, _project_id} <- required_project_id(issue_attrs),
         true <- repo_available?() || {:error, :repo_unavailable} do
      Repo.transaction(fn ->
        issue = upsert_admission_issue!(issue_attrs)
        issue = Repo.one!(from(i in IssueRecord, where: i.id == ^issue.id, lock: "FOR UPDATE"))
        active_run = Repo.one(from(r in RunRecord, where: r.issue_id == ^issue.id and r.status == "running", limit: 1))
        replaced_run = replace_or_reject_active_run!(active_run, issue, opts)

        attrs =
          run_attrs
          |> Map.put(:issue_id, issue.id)
          |> Map.put_new(:project_id, issue.project_id)
          |> Map.put_new(:status, "running")
          |> Map.put_new(:started_at, DateTime.utc_now())

        run = %RunRecord{id: Map.get(run_attrs, :id)} |> RunRecord.changeset(attrs) |> Repo.insert!()
        %{issue: issue, run: run, replaced_run: replaced_run}
      end)
    end
  end

  @spec update_run(RunRecord.t(), map()) :: {:ok, RunRecord.t()} | {:error, Ecto.Changeset.t()}
  def update_run(%RunRecord{} = run, attrs),
    do: run |> RunRecord.changeset(attrs) |> Repo.update()

  @spec finish_run(String.t(), String.t(), :completed | SymphonyElixir.RunFailure.t(), keyword()) ::
          {:ok, RunRecord.t()} | {:error, term()}
  def finish_run(run_id, status, terminal, opts \\ [])
      when is_binary(run_id) and is_binary(status) do
    RunLifecycle.finish_run(__MODULE__, run_id, status, terminal, opts)
  end

  @spec get_run(String.t()) :: RunRecord.t() | nil
  def get_run(id) when is_binary(id) do
    if repo_available?(), do: Repo.get(RunRecord, id)
  end

  @spec get_issue_by_identifier(String.t()) :: IssueRecord.t() | nil | {:error, read_error()}
  def get_issue_by_identifier(identifier) when is_binary(identifier) do
    read(fn -> Repo.get_by(IssueRecord, identifier: identifier) end)
  end

  @spec get_issue(String.t(), String.t()) :: IssueRecord.t() | nil
  def get_issue(project_id, identifier) when is_binary(project_id) and is_binary(identifier) do
    if repo_available?(), do: Repo.get_by(IssueRecord, project_id: project_id, identifier: identifier)
  end

  @spec put_review_intent(map()) :: {:ok, ReviewJob.t()} | {:error, term()}
  def put_review_intent(attrs), do: ReviewStore.put_intent(attrs)

  @spec arm_review_job(ReviewJob.t()) :: {:ok, ReviewJob.t()} | {:error, term()}
  def arm_review_job(job), do: ReviewStore.arm(job)

  @spec list_blocked_issues() :: [IssueRecord.t()] | {:error, read_error()}
  def list_blocked_issues do
    read(fn ->
      Repo.all(from(issue in IssueRecord, where: not is_nil(issue.blocking_decision)))
    end)
  end

  @spec update_issue(IssueRecord.t(), map()) ::
          {:ok, IssueRecord.t()} | {:error, Ecto.Changeset.t()}
  def update_issue(%IssueRecord{} = issue, attrs),
    do: issue |> IssueRecord.changeset(attrs) |> Repo.update()

  @spec compare_and_clear_blocking_decision(String.t(), map()) ::
          {:ok, :cleared | :replaced} | {:error, :repo_unavailable}
  def compare_and_clear_blocking_decision(identifier, decision)
      when is_binary(identifier) and is_map(decision) do
    if repo_available?() do
      {count, _rows} =
        Repo.update_all(
          from(issue in IssueRecord,
            where:
              issue.identifier == ^identifier and
                issue.blocking_decision == ^decision
          ),
          set: [blocking_decision: nil, no_progress_streak: 0]
        )

      {:ok, if(count == 1, do: :cleared, else: :replaced)}
    else
      {:error, :repo_unavailable}
    end
  end

  @spec list_runs_for_issue(String.t(), keyword()) :: [RunRecord.t()] | {:error, read_error()}
  def list_runs_for_issue(identifier, opts \\ []) when is_binary(identifier) do
    limit = Keyword.get(opts, :limit, 100)

    read(fn ->
      Repo.all(
        from(r in RunRecord,
          where: r.issue_identifier == ^identifier,
          order_by: [desc: r.started_at],
          limit: ^limit
        )
      )
    end)
  end

  @spec get_event(String.t()) :: EventRecord.t() | nil | {:error, read_error()}
  def get_event(id), do: read(fn -> Repo.get(EventRecord, id) end)

  @spec worker_event_transaction((-> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def worker_event_transaction(fun) do
    if repo_available?() do
      Repo.transaction(fn -> worker_event_result(fun.()) end)
    else
      {:error, :repo_unavailable}
    end
  end

  defp worker_event_result({:ok, result}), do: result
  defp worker_event_result({:error, reason}), do: Repo.rollback(reason)

  @spec record_event(map()) :: {:ok, EventRecord.t()} | {:error, term()}
  def record_event(attrs) do
    if repo_available?() do
      attrs = Map.put_new(attrs, :occurred_at, DateTime.utc_now())
      %EventRecord{} |> EventRecord.changeset(attrs) |> Repo.insert()
    else
      {:error, :repo_unavailable}
    end
  end

  @spec cancel_conflict_requeue(EventRecord.t()) :: {:ok, EventRecord.t()} | {:error, term()}
  def cancel_conflict_requeue(%EventRecord{event_type: "issue.merge_conflict_requeued"} = event) do
    if repo_available?(), do: Repo.delete(event), else: {:error, :repo_unavailable}
  end

  @spec record_workspace(map()) :: {:ok, WorkspaceRecord.t()} | {:error, term()}
  def record_workspace(attrs) do
    if repo_available?() do
      attrs = Map.put_new(attrs, :created_at, DateTime.utc_now())
      %WorkspaceRecord{} |> WorkspaceRecord.changeset(attrs) |> Repo.insert()
    else
      {:error, :repo_unavailable}
    end
  end

  @spec list_runs(keyword()) :: [RunRecord.t()] | {:error, read_error()}
  def list_runs(opts \\ []) do
    limit = Keyword.get(opts, :limit, 100)

    read(fn ->
      RunRecord
      |> run_filters(opts)
      |> order_runs()
      |> limit(^limit)
      |> Repo.all()
    end)
  end

  @spec list_runs_page(keyword()) ::
          %{entries: [RunRecord.t()], has_more?: boolean(), next_cursor: String.t() | nil}
          | {:error, read_error()}
  def list_runs_page(opts \\ []) do
    page_size = opts |> Keyword.get(:page_size, 25) |> max(1)
    cursor = Keyword.get(opts, :cursor)

    read(fn ->
      entries =
        RunRecord
        |> run_filters(opts)
        |> maybe_apply_run_cursor(cursor)
        |> order_runs()
        |> limit(^(page_size + 1))
        |> Repo.all()

      {page_entries, overflow} = Enum.split(entries, page_size)

      %{
        entries: page_entries,
        has_more?: overflow != [],
        next_cursor: next_run_cursor(List.last(page_entries), overflow != [])
      }
    end)
  end

  @spec list_events(keyword()) :: [EventRecord.t()] | {:error, read_error()}
  def list_events(opts \\ []) do
    limit = Keyword.get(opts, :limit, 100)

    read(fn ->
      EventRecord
      |> maybe_filter_event_issue(Keyword.get(opts, :issue_identifier))
      |> maybe_filter_event_run(Keyword.get(opts, :run_id))
      |> filter_event_payload(opts[:payload])
      |> maybe_filter_event_type(Keyword.get(opts, :event_type))
      |> maybe_filter_event_project(Keyword.get(opts, :project_id))
      |> order_events(Keyword.get(opts, :order, :desc))
      |> limit(^limit)
      |> Repo.all()
    end)
  end

  @spec list_analytics_runs() :: [RunRecord.t()] | {:error, read_error()}
  def list_analytics_runs, do: read(fn -> Repo.all(order_runs(RunRecord)) end)

  @spec list_analytics_events() :: [EventRecord.t()] | {:error, read_error()}
  def list_analytics_events, do: read(fn -> Repo.all(order_events(EventRecord, :asc)) end)

  @spec list_analytics_issues() :: [IssueRecord.t()] | {:error, read_error()}
  def list_analytics_issues, do: read(fn -> Repo.all(IssueRecord) end)

  defp read(fun) do
    if repo_available?() do
      PersistenceProvider.read(fun)
    else
      {:error, :repo_unavailable}
    end
  end

  defp upsert_admission_issue!(attrs) do
    fields = [:tracker_issue_id, :title, :url, :labels, :snapshot, :updated_at]

    existing = Repo.get_by(IssueRecord, project_id: attrs.project_id, identifier: attrs.identifier)
    attrs = preserve_routing_since(existing, attrs)

    %IssueRecord{}
    |> IssueRecord.changeset(attrs)
    |> Repo.insert!(
      on_conflict: {:replace, fields},
      conflict_target: [:project_id, :identifier],
      returning: true
    )
  end

  defp preserve_routing_since(nil, attrs), do: attrs

  defp preserve_routing_since(existing, %{snapshot: snapshot} = attrs) when is_map(snapshot) do
    previous = Map.get(existing, :snapshot) || %{}
    Map.put(attrs, :snapshot, RoutingProjection.preserve_wait_since(previous, snapshot))
  end

  defp preserve_routing_since(_existing, attrs), do: attrs

  defp replace_or_reject_active_run!(nil, _issue, _opts), do: nil

  defp replace_or_reject_active_run!(active_run, issue, opts) do
    cutoff = Keyword.get(opts, :orphan_cutoff)

    if Keyword.get(opts, :manual_rerun?, false) and orphaned_before?(active_run, cutoff) do
      now = Keyword.get(opts, :now, DateTime.utc_now())

      failure =
        RunFailure.classify(
          {:assignment_expired,
           %{
             reason: "operator_manual_rerun",
             phase: "admission",
             prior_run_id: active_run.id
           }}
        )

      case RunLifecycle.finish_run(__MODULE__, active_run.id, "failed", failure, finished_at: now) do
        {:ok, replaced_run} ->
          record_replaced_orphan_event!(issue, replaced_run, failure, now)
          replaced_run

        {:error, reason} ->
          Repo.rollback(reason)
      end
    else
      Repo.rollback({:active_run, active_run.id})
    end
  end

  defp orphaned_before?(%RunRecord{started_at: %DateTime{} = started_at}, %DateTime{} = cutoff),
    do: DateTime.compare(started_at, cutoff) == :lt

  defp orphaned_before?(_run, _cutoff), do: false

  defp record_replaced_orphan_event!(issue, run, failure, now) do
    fields = RunFailure.terminal_fields(failure)

    %EventRecord{}
    |> EventRecord.changeset(%{
      project_id: issue.project_id,
      run_id: run.id,
      issue_identifier: issue.identifier,
      event_type: "run.failed",
      occurred_at: now,
      payload: %{
        "failure_reason" => fields.failure_reason,
        "failure_evidence" => fields.failure_evidence
      }
    })
    |> Repo.insert!()
  end

  defp publish_runtime_snapshot({:ok, persisted} = success) do
    case RuntimeWorkflowStore.force_reload() do
      :ok -> success
      {:error, reason} -> {:error, {:runtime_publication_failed, persisted, reason}}
    end
  end

  defp publish_runtime_snapshot(other), do: other

  defp maybe_filter_event_project(query, project_id)
       when is_binary(project_id) and project_id != "" do
    where(query, [e], e.project_id == ^project_id)
  end

  defp maybe_filter_event_project(query, _project_id), do: query

  defp run_filters(query, opts) do
    query
    |> maybe_filter_run_status(Keyword.get(opts, :status))
    |> maybe_filter_run_kind(Keyword.get(opts, :kind))
    |> maybe_filter_run_project(Keyword.get(opts, :project_id))
  end

  defp maybe_filter_run_project(query, project_id)
       when is_binary(project_id) and project_id != "" do
    where(query, [r], r.project_id == ^project_id)
  end

  defp maybe_filter_run_project(query, _project_id), do: query

  defp maybe_filter_run_status(query, status) when is_binary(status) and status != "" do
    where(query, [r], r.status == ^status)
  end

  defp maybe_filter_run_status(query, _status), do: query

  defp maybe_filter_run_kind(query, kind) when is_binary(kind) and kind != "" do
    where(query, [r], r.kind == ^kind)
  end

  defp maybe_filter_run_kind(query, _kind), do: query

  defp maybe_apply_run_cursor(query, nil), do: query
  defp maybe_apply_run_cursor(query, ""), do: query

  defp maybe_apply_run_cursor(query, cursor) when is_binary(cursor) do
    case decode_run_cursor(cursor) do
      {:ok, inserted_at, id} ->
        where(
          query,
          [r],
          r.inserted_at < ^inserted_at or (r.inserted_at == ^inserted_at and r.id < ^id)
        )

      :error ->
        query
    end
  end

  defp order_runs(query), do: order_by(query, [r], desc: r.inserted_at, desc: r.id)

  defp next_run_cursor(_run, false), do: nil
  defp next_run_cursor(nil, _has_more), do: nil

  defp next_run_cursor(run, true) do
    encoded =
      Jason.encode!(%{"inserted_at" => DateTime.to_iso8601(run.inserted_at), "id" => run.id})

    Base.url_encode64(encoded, padding: false)
  end

  defp decode_run_cursor(cursor) do
    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, %{"inserted_at" => inserted_at, "id" => id}} <- Jason.decode(json),
         {:ok, datetime, _offset} <- DateTime.from_iso8601(inserted_at),
         true <- is_binary(id) do
      {:ok, datetime, id}
    else
      _ -> :error
    end
  end

  defp order_events(query, :asc), do: order_by(query, [e], asc: e.occurred_at)
  defp order_events(query, "asc"), do: order_by(query, [e], asc: e.occurred_at)
  defp order_events(query, _order), do: order_by(query, [e], desc: e.occurred_at)

  defp maybe_filter_event_issue(query, issue_identifier)
       when is_binary(issue_identifier) and issue_identifier != "" do
    where(query, [e], e.issue_identifier == ^issue_identifier)
  end

  defp maybe_filter_event_issue(query, _issue_identifier), do: query

  defp maybe_filter_event_run(query, run_id) when is_binary(run_id) and run_id != "" do
    where(query, [e], e.run_id == ^run_id)
  end

  defp maybe_filter_event_run(query, _run_id), do: query

  defp filter_event_payload(query, nil), do: query
  defp filter_event_payload(query, payload), do: where(query, [e], fragment("? @> ?", e.payload, type(^payload, :map)))

  defp maybe_filter_event_type(query, event_type)
       when is_binary(event_type) and event_type != "" do
    where(query, [e], e.event_type == ^event_type)
  end

  defp maybe_filter_event_type(query, _event_type), do: query

  @spec get_user(String.t()) :: User.t() | nil
  def get_user(username) when is_binary(username) do
    if repo_available?(), do: Repo.get_by(User, username: username)
  end

  @spec upsert_user(map()) :: {:ok, User.t()} | {:error, term()}
  def upsert_user(attrs) do
    if repo_available?() do
      existing = attrs |> Map.get(:username) |> get_user()
      (existing || %User{}) |> User.changeset(attrs) |> Repo.insert_or_update()
    else
      {:error, :repo_unavailable}
    end
  end

  @spec worker_protocol_version() :: String.t()
  defdelegate worker_protocol_version(), to: WorkerRegistry

  @spec worker_heartbeat_interval_seconds() :: pos_integer()
  defdelegate worker_heartbeat_interval_seconds(), to: WorkerRegistry

  @spec worker_lease_duration_seconds() :: pos_integer()
  defdelegate worker_lease_duration_seconds(), to: WorkerRegistry

  @spec worker_registration_token() :: String.t() | nil
  defdelegate worker_registration_token(), to: WorkerRegistry

  @spec valid_worker_registration_token?(String.t() | nil) :: boolean()
  defdelegate valid_worker_registration_token?(token), to: WorkerRegistry

  @spec register_worker(map()) :: {:ok, map()} | {:error, term()}
  defdelegate register_worker(attrs), to: WorkerRegistry

  @spec list_workers(keyword()) :: list()
  defdelegate list_workers(opts \\ []), to: WorkerRegistry

  @spec list_worker_sessions(keyword()) :: list()
  defdelegate list_worker_sessions(opts \\ []), to: WorkerRegistry

  @spec available_worker_slots(keyword()) :: non_neg_integer()
  defdelegate available_worker_slots(opts \\ []), to: WorkerRegistry

  @spec active_worker_session(String.t(), String.t()) :: {:ok, term(), term()} | {:error, term()}
  defdelegate active_worker_session(worker_id, session_id), to: WorkerRegistry

  @spec worker_session_identity(String.t(), String.t()) :: {:ok, term(), term()} | {:error, term()}
  defdelegate worker_session_identity(worker_id, session_id), to: WorkerRegistry

  @spec fresh_worker_session(String.t(), String.t(), keyword()) :: {:ok, term(), term()} | {:error, term()}
  defdelegate fresh_worker_session(worker_id, session_id, opts \\ []), to: WorkerRegistry

  @spec heartbeat_worker(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  defdelegate heartbeat_worker(worker_id, session_id), to: WorkerRegistry

  @spec expire_stale_worker_sessions(keyword()) :: non_neg_integer()
  defdelegate expire_stale_worker_sessions(opts \\ []), to: WorkerRegistry
end
