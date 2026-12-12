defmodule SymphonyElixir.Codex.DynamicToolCommentTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Codex.LinearToolAudit.PanelRecorder
  alias SymphonyElixir.Linear.Issue

  test "same-issue workpad update preserves sections and audits metadata without comment text" do
    payload = %{"comment_id" => "workpad", "comment" => "private workpad", "result" => %{"completed" => "yes"}, "references" => %{"commit" => "abc"}}
    expected = %{"success" => true, "operation" => "updated", "comment" => %{"id" => "workpad", "updatedAt" => "2026-12-07T00:00:00Z"}}

    response =
      run_update(payload, fn query, variables ->
        cond do
          query =~ "SymphonyLinearTaskComments" ->
            assert variables == %{"id" => "issue-1", "after" => nil}
            comments_response([%{"id" => "workpad", "body" => "## Codex Workpad"}])

          query =~ "commentUpdate" ->
            assert variables == %{"id" => "workpad", "body" => "private workpad\n\nResult:\n```json\n{\n  \"completed\": \"yes\"\n}\n```\n\nReferences:\n```json\n{\n  \"commit\": \"abc\"\n}\n```"}
            {:ok, %{"data" => %{"commentUpdate" => Map.delete(expected, "operation")}}}

          true ->
            flunk("Only ownership read and commentUpdate are allowed")
        end
      end)

    assert response["success"] == true
    assert Jason.decode!(response["output"]) == %{"comment_update" => expected, "issue_update" => nil, "reference_links" => [], "requested_state" => nil}
    [event] = FakePersistence.list_events(event_type: "linear.tool_call")
    assert event.payload.result["comment_update"] == expected
    assert event.payload.arguments == Map.delete(payload, "comment")
  end

  test "ownership lookup reaches older comments through pagination" do
    response =
      run_update(%{"comment_id" => "older", "comment" => "updated"}, fn query, variables ->
        cond do
          query =~ "SymphonyLinearTaskComments" and variables["after"] == nil ->
            comments_response([], true, "next")

          query =~ "SymphonyLinearTaskComments" ->
            assert variables == %{"id" => "issue-1", "after" => "next"}
            assert query =~ "nodes { id body }"
            comments_response([%{"id" => "older", "body" => "\n\n## Codex Workpad\nProgress"}])

          query =~ "commentUpdate" ->
            {:ok, %{"data" => %{"commentUpdate" => %{"success" => true, "comment" => %{"id" => "older"}}}}}

          true ->
            flunk("Unexpected mutation")
        end
      end)

    assert response["success"] == true
  end

  test "only the stored first non-empty line can authorize a workpad update" do
    payload = %{"comment_id" => "target", "comment" => "## Codex Workpad\nUpdated"}

    for body <- ["Please address my review.", "", "Progress\n## Codex Workpad", "## Codex Workpad draft", " ## Codex Workpad"] do
      response =
        run_update(payload, fn query, _ ->
          assert String.starts_with?(query, "query SymphonyLinearTaskComments")
          comments_response([%{"id" => "target", "body" => body}])
        end)

      assert response["success"] == false
      assert Jason.decode!(response["output"])["error"]["code"] == "linear_comment_not_workpad"
    end
  end

  test "interaction contract rejects cross-issue, unknown and malformed IDs before any mutation" do
    for id <- ["other-issue-comment", "unknown", "{malformed}"] do
      response =
        run_update(%{"comment_id" => id, "comment" => "private", "description" => "changed", "references" => %{"url" => "https://example.com/proof"}}, fn query, variables ->
          assert String.starts_with?(query, "query SymphonyLinearTaskComments")
          assert variables["id"] == "issue-1"
          comments_response([%{"id" => "current-issue-comment"}])
        end)

      assert response["success"] == false
      assert Jason.decode!(response["output"])["error"]["code"] == "linear_comment_not_found"
    end
  end

  test "invalid IDs fail normalization before reads or writes" do
    for id <- ["", " ", 123, []] do
      response = run_update(%{"comment_id" => id, "comment" => "private"}, fn _, _ -> flunk("Invalid field must not reach Linear") end)
      assert response["success"] == false
      assert Jason.decode!(response["output"])["error"]["code"] == "invalid_update_field"
    end
  end

  test "ownership transport and malformed responses fail closed" do
    for result <- [{:error, :unavailable}, {:ok, %{"errors" => [%{"message" => "unavailable"}]}}, {:ok, %{"data" => %{"issue" => nil}}}] do
      response =
        run_update(%{"comment_id" => "workpad", "comment" => "private"}, fn query, _ ->
          assert String.starts_with?(query, "query SymphonyLinearTaskComments")
          result
        end)

      assert response["success"] == false
      assert Jason.decode!(response["output"])["error"]["code"] == "linear_comment_ownership_check_failed"
    end
  end

  test "failed commentUpdate is typed and does not append or audit response body" do
    response =
      run_update(%{"comment_id" => "workpad", "comment" => "private"}, fn query, _ ->
        cond do
          query =~ "SymphonyLinearTaskComments" -> comments_response([%{"id" => "workpad", "body" => "## Codex Workpad"}])
          query =~ "commentUpdate" -> {:ok, %{"errors" => [%{"message" => "private"}]}}
          true -> flunk("No append fallback is allowed")
        end
      end)

    assert response["success"] == false
    assert Jason.decode!(response["output"])["error"]["code"] == "linear_comment_update_failed"
    [event] = FakePersistence.list_events(event_type: "linear.tool_call")
    assert event.payload.error.code == "linear_comment_update_failed"
    assert event.payload.arguments == %{"comment_id" => "workpad"}
  end

  test "absent ID creates exactly one comment and blank bodies skip writes" do
    response =
      run_update(%{"comment" => "append"}, fn query, variables ->
        assert query =~ "commentCreate"
        assert variables == %{"issueId" => "issue-1", "body" => "append"}
        {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "new"}}}}}
      end)

    assert response["success"] == true
    assert Jason.decode!(response["output"])["comment_update"] == %{"success" => true, "operation" => "created", "comment" => %{"id" => "new"}}
    blank = run_update(%{"comment" => "  "}, fn _, _ -> flunk("Blank append must skip writes") end)
    assert blank["success"] == true
    assert Jason.decode!(blank["output"])["comment_update"] == nil
  end

  test "explicit ID with an empty body clears the owned comment" do
    response =
      run_update(%{"comment_id" => "workpad", "comment" => ""}, fn query, variables ->
        cond do
          query =~ "SymphonyLinearTaskComments" ->
            comments_response([%{"id" => "workpad", "body" => "## Codex Workpad"}])

          query =~ "commentUpdate" ->
            assert variables == %{"id" => "workpad", "body" => ""}
            {:ok, %{"data" => %{"commentUpdate" => %{"success" => true}}}}

          true ->
            flunk("Only the owned comment may be changed")
        end
      end)

    assert response["success"] == true
    assert Jason.decode!(response["output"])["comment_update"]["operation"] == "updated"
  end

  defp run_update(payload, graphql) do
    DynamicTool.execute("linear_task_update", payload,
      issue: %Issue{id: "issue-1", identifier: "SYM-198"},
      profile: "implementation",
      audit_recorder: &PanelRecorder.record/2,
      graphql: graphql
    )
  end

  defp comments_response(nodes, has_next_page \\ false, cursor \\ nil) do
    {:ok, %{"data" => %{"issue" => %{"comments" => %{"nodes" => nodes, "pageInfo" => %{"hasNextPage" => has_next_page, "endCursor" => cursor}}}}}}
  end
end
