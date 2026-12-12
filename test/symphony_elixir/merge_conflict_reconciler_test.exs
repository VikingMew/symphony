defmodule SymphonyElixir.MergeConflictReconcilerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.MergeConflictReconciler
  alias SymphonyElixir.TestSupport.FakePersistence

  @issue %Issue{id: "issue-17", identifier: "SYM-17", state: "Ready to Merge", branch_name: "feature"}
  @project %Schema.Project{repository_url: "git@github.com:acme/app.git", default_branch: "main"}
  @pr %{url: "https://github.com/acme/app/pull/17", repository: "acme/app", base: "main", head: "feature", conflicting: true}
  @handoff %{
    event_type: "run.phase",
    issue_identifier: @issue.identifier,
    run_id: "run-handoff",
    payload: %{"phase" => "implementation_handoff", "status" => "completed", "url" => @pr.url, "repository" => @pr.repository, "base" => @pr.base, "head" => @pr.head}
  }
  @record %{identifier: @issue.identifier, tracker_issue_id: @issue.id, state: @issue.state, blocking_decision: nil}
  @event "issue.merge_conflict_requeued"

  setup do
    previous = Application.get_env(:symphony_elixir, :persistence_module)
    Application.put_env(:symphony_elixir, :persistence_module, FakePersistence)
    FakePersistence.reset!()
    FakePersistence.put_issues([@record])
    FakePersistence.put_events([@handoff])

    on_exit(fn ->
      if previous do
        Application.put_env(:symphony_elixir, :persistence_module, previous)
      else
        Application.delete_env(:symphony_elixir, :persistence_module)
      end
    end)
  end

  test "one transition survives polling and redelivery of the same PR" do
    assert :requeued = poll_conflict(update_state: fn "issue-17", "Ready" -> :ok end)
    assert :stale = poll_conflict()
    assert {:ok, _} = FakePersistence.record_event(%{@handoff | run_id: "next-run"})
    assert :stale = poll_conflict()
    assert {:ok, nil} = MergeConflictReconciler.recovery(FakePersistence, %{@issue | state: "Ready"}, @project)
    assert [%{run_id: "run-handoff", payload: payload}] = FakePersistence.list_events(event_type: @event)

    assert payload == %{
             "issue_id" => @issue.id,
             "url" => @pr.url,
             "repository" => @pr.repository,
             "base" => @pr.base,
             "head" => @pr.head,
             "handoff_run_id" => "run-handoff",
             "count" => 1
           }

    assert FakePersistence.get_issue_by_identifier(@issue.identifier).blocking_decision == nil
  end

  test "missing or incomplete latest handoff never authorizes an older one" do
    for events <- [
          [],
          [%{@handoff | run_id: nil}, @handoff],
          [put_in(@handoff.payload["repository"], "other/app")],
          [put_in(@handoff.payload["base"], "release")],
          [put_in(@handoff.payload["base"], nil)]
        ] do
      FakePersistence.put_events(events)
      assert :stale = poll_conflict()
      assert_unchanged()
    end
  end

  test "changes to state, branch, handoff run or PR during revalidation are stale" do
    for issue <- [%{@issue | state: "In Progress"}, %{@issue | branch_name: "changed"}] do
      assert :stale = poll_conflict(issue_state_fetcher: fn _ -> {:ok, [issue]} end)
    end

    for field <- [:url, :repository, :head, :base] do
      assert :stale = second_lookup({:ok, Map.put(@pr, field, "changed")})
    end

    assert :stale =
             poll_conflict(
               issue_state_fetcher: fn _ ->
                 FakePersistence.put_events([%{@handoff | run_id: "new"}])
                 {:ok, [@issue]}
               end
             )

    assert_unchanged()
  end

  test "unknown, unavailable and missing open PR are unchanged on either lookup" do
    for response <- [{:ok, nil}, {:ok, %{@pr | conflicting: false}}, {:error, {:github_http_request_failed, "timeout"}}] do
      assert :unchanged = poll_conflict(mergeability: fn _, _, _ -> response end)
      assert :unchanged = second_lookup(response)
      assert_unchanged()
    end
  end

  test "running work and unresolved review decisions prevent requeue" do
    FakePersistence.put_runs([%{status: "running", issue_identifier: @issue.identifier}])
    assert :stale = poll_conflict()
    assert_unchanged()
    FakePersistence.put_runs([])
    decision = %{"reason" => "review_findings"}
    FakePersistence.put_issues([%{@record | blocking_decision: decision}])
    assert :stale = poll_conflict()
    assert_unchanged(decision)
  end

  test "failed event write leaves Linear untouched and the next transition has recovery evidence" do
    FakePersistence.fail_next_event(:repo_unavailable)
    assert {:error, :repo_unavailable} = poll_conflict()
    assert_unchanged()

    assert :requeued =
             poll_conflict(
               update_state: fn "issue-17", "Ready" ->
                 ready = %{@issue | state: "Ready"}
                 assert {:ok, recovery} = MergeConflictReconciler.recovery(FakePersistence, ready, @project)

                 assert Map.take(recovery, ~w(url head base handoff_run_id)) ==
                          %{"url" => @pr.url, "head" => "feature", "base" => "main", "handoff_run_id" => "run-handoff"}

                 :ok
               end
             )

    assert [%{payload: %{"count" => 1}}] = FakePersistence.list_events(event_type: @event)
  end

  test "failed Linear update leaves the budget available" do
    assert {:error, :unavailable} = poll_conflict(update_state: fn _, _ -> {:error, :unavailable} end)
    assert_unchanged()
    assert :requeued = poll_conflict(update_state: fn _, _ -> :ok end)
  end

  defp second_lookup(response) do
    poll_conflict(
      issue_state_fetcher: fn _ -> {:ok, [%{@issue | title: "fresh"}]} end,
      mergeability: fn
        %{title: "fresh"}, _, _ -> response
        _, _, _ -> {:ok, @pr}
      end
    )
  end

  defp poll_conflict(overrides \\ []) do
    defaults = [
      mergeability: fn _, _, _ -> {:ok, @pr} end,
      issue_state_fetcher: fn _ -> {:ok, [@issue]} end,
      update_state: fn _, _ -> flunk("unexpected transition") end
    ]

    MergeConflictReconciler.reconcile(@issue, @project, Keyword.merge(defaults, overrides))
  end

  defp assert_unchanged(decision \\ nil) do
    assert FakePersistence.list_events(event_type: @event) == []
    assert FakePersistence.get_issue_by_identifier(@issue.identifier).blocking_decision == decision
  end
end
