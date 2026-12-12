defmodule SymphonyElixir.MergeConflictReconciler do
  @moduledoc "Requeues a confirmed conflict once per issue and handed-off PR."

  require Logger

  alias SymphonyElixir.GitHub.PullRequest
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.{PersistenceProvider, Tracker}

  @ready_to_merge "Ready to Merge"
  @requeued "issue.merge_conflict_requeued"
  @requeue_limit 1
  @completed %{"phase" => "implementation_handoff", "status" => "completed"}
  @identity ~w(url repository base head)

  @type result :: :unchanged | :stale | :requeued | {:error, term()}

  @spec reconcile(Issue.t(), map(), keyword()) :: result()
  def reconcile(issue, project, opts \\ []) do
    persistence = PersistenceProvider.module()
    update = Keyword.get(opts, :update_state, &Tracker.update_issue_state/2)

    with {:ok, handoff, count} <- eligible(persistence, issue, project),
         :ok <- confirm_conflict(issue, project, handoff, opts),
         {:ok, fresh} <- fetch_ready_issue(issue, opts),
         :ok <- confirm_conflict(fresh, project, handoff, opts),
         {:ok, ^handoff, ^count} <- eligible(persistence, fresh, project),
         {:ok, event} <- record_requeue(persistence, issue, handoff, count + 1),
         :ok <- transition_to_ready(persistence, issue, event, update) do
      :requeued
    else
      {:ok, _changed, _count} ->
        :stale

      :stale ->
        :stale

      :unchanged ->
        :unchanged

      {:error, reason} ->
        Logger.error("Merge conflict reconciliation failed",
          event: "issue.merge_conflict_reconciliation_failed",
          operation: "reconcile",
          location: "SymphonyElixir.MergeConflictReconciler.reconcile/3",
          expected_shape: "current handoff and successful Ready transition with recorded event",
          error_code: "merge_conflict_reconciliation_failed",
          offending_value: reason,
          retryable: true,
          issue_id: issue.id,
          issue_identifier: issue.identifier
        )

        {:error, reason}
    end
  end

  defp eligible(persistence, %Issue{state: @ready_to_merge} = issue, project) do
    with {:ok, handoff} <- latest_handoff_identity(persistence, issue, project),
         %{blocking_decision: nil} <- persistence.get_issue_by_identifier(issue.identifier),
         runs when is_list(runs) <- persistence.list_runs_for_issue(issue.identifier),
         false <- Enum.any?(runs, &(&1.status == "running")),
         events when length(events) < @requeue_limit <- requeues(persistence, issue, handoff) do
      {:ok, handoff, length(events)}
    else
      {:error, _reason} = error -> error
      _ -> :stale
    end
  end

  defp eligible(_persistence, _issue, _project), do: :stale

  defp latest_handoff_identity(persistence, issue, project) do
    filters = [issue_identifier: issue.identifier, event_type: "run.phase", payload: @completed, limit: 1]

    with [event] <- persistence.list_events(filters),
         run when is_binary(run) and run != "" <- event.run_id,
         {:ok, repository} <- PullRequest.project_repository(project),
         %{"repository" => ^repository, "base" => base, "head" => head, "url" => url} = identity
         when base == project.default_branch and head == issue.branch_name and is_binary(url) and url != "" <-
           Map.take(event.payload, @identity) do
      {:ok, Map.put(identity, "handoff_run_id", run)}
    else
      {:error, _reason} = error -> error
      _ -> :stale
    end
  end

  defp requeues(persistence, issue, handoff) do
    filters = [issue_identifier: issue.identifier, event_type: @requeued, payload: %{"url" => handoff["url"]}]
    persistence.list_events([limit: @requeue_limit] ++ filters)
  end

  defp confirm_conflict(issue, project, handoff, opts) do
    lookup = Keyword.get(opts, :mergeability, &PullRequest.mergeability/3)

    case lookup.(issue, project, Keyword.get(opts, :github_opts, [])) do
      {:ok, %{conflicting: true} = pr} ->
        identity = %{"url" => pr.url, "repository" => pr.repository, "base" => pr.base, "head" => pr.head}
        if identity == Map.take(handoff, @identity) and issue.branch_name == pr.head, do: :ok, else: :stale

      _ ->
        :unchanged
    end
  end

  defp fetch_ready_issue(issue, opts) do
    fetch = Keyword.get(opts, :issue_state_fetcher, &Tracker.fetch_issue_states_by_ids/1)

    case fetch.([issue.id]) do
      {:ok, [%Issue{state: @ready_to_merge} = fresh]} when fresh.id == issue.id and fresh.identifier == issue.identifier -> {:ok, fresh}
      {:ok, _issues} -> :stale
      {:error, reason} -> {:error, {:issue_state_revalidation_failed, reason}}
    end
  end

  defp transition_to_ready(persistence, issue, event, update) do
    case update.(issue.id, "Ready") do
      :ok ->
        :ok

      {:error, reason} ->
        case persistence.cancel_conflict_requeue(event) do
          {:ok, _} -> {:error, reason}
          {:error, failure} -> {:error, {:requeue_cancellation_failed, reason, failure}}
        end
    end
  end

  defp record_requeue(persistence, issue, handoff, count) do
    persistence.record_event(%{
      run_id: handoff["handoff_run_id"],
      issue_identifier: issue.identifier,
      event_type: @requeued,
      payload: Map.merge(handoff, %{"issue_id" => issue.id, "count" => count})
    })
  end

  @spec recovery(module(), Issue.t(), map()) :: {:ok, map() | nil} | {:error, term()}
  def recovery(persistence, %Issue{state: "Ready"} = issue, project) do
    with [event] <- persistence.list_events(issue_identifier: issue.identifier, event_type: @requeued, limit: 1),
         {:ok, handoff} <- latest_handoff_identity(persistence, issue, project),
         true <- event.run_id == handoff["handoff_run_id"] and Map.take(event.payload, @identity) == Map.take(handoff, @identity) do
      instructions = """
      Conflict recovery for #{handoff["url"]} on #{handoff["head"]}. This overrides ordinary pull and merge instructions.
      Fetch origin and first rebase this branch onto the latest origin/#{handoff["base"]}. Resolve only unambiguous conflicts.
      If intent is unclear leave the rebase in progress, record the paths and ambiguity in the workpad and stop without handoff.
      Run required gates. Push the rebased original branch with an explicit lease against the fetched task SHA
      (--force-with-lease=#{handoff["head"]}:$(git rev-parse origin/#{handoff["head"]})).
      Reuse this PR through create_pull_request and submit handoff with its proof. Never merge the PR.
      """

      {:ok, Map.put(handoff, "instructions", instructions)}
    else
      {:error, _reason} = error -> error
      _ -> {:ok, nil}
    end
  end

  def recovery(_persistence, _issue, _project), do: {:ok, nil}
end
