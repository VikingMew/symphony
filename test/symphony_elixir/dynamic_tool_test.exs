defmodule SymphonyElixir.Codex.DynamicToolTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Codex.{DynamicTool, LinearToolAudit}
  alias SymphonyElixir.Codex.LinearToolAudit.PanelRecorder
  alias SymphonyElixir.Linear.Issue

  @valid_body Path.expand("../fixtures/pull_request_body.md", __DIR__) |> File.read!()

  test "tool_specs advertises restricted task and pull request tools" do
    specs = DynamicTool.tool_specs()
    assert %{"inputSchema" => %{"type" => "object", "properties" => read_props}} = Enum.find(specs, &(&1["name"] == "linear_task_read"))
    assert %{"inputSchema" => %{"type" => "object", "properties" => update_props}} = Enum.find(specs, &(&1["name"] == "linear_task_update"))
    assert %{"inputSchema" => %{"type" => "object", "properties" => create_props}} = Enum.find(specs, &(&1["name"] == "linear_issue_create"))

    assert %{"inputSchema" => %{"required" => ["title", "body"]}} =
             Enum.find(specs, &(&1["name"] == "create_pull_request"))

    assert Map.has_key?(read_props, "include_activity")
    assert Map.has_key?(read_props, "activity_limit")
    assert Map.has_key?(update_props, "comment")
    assert update_props["comment_id"]["type"] == ["string", "null"]
    assert Enum.find(specs, &(&1["name"] == "linear_task_update"))["inputSchema"]["additionalProperties"] == false
    assert Map.has_key?(update_props, "target_state")
    assert Map.has_key?(create_props, "evidence")
    assert Enum.any?(DynamicTool.tool_specs(), &(&1["name"] == "linear_graphql")) == false
  end

  test "unsupported tools return a failure payload with the supported tool list" do
    response = DynamicTool.execute("not_a_real_tool", %{})

    assert response["success"] == false

    assert Jason.decode!(response["output"]) == %{
             "error" => %{
               "code" => "dynamic_tool_failed",
               "message" => ~s(Unsupported dynamic tool: "not_a_real_tool".),
               "retryable" => false,
               "supportedTools" => [
                 "linear_task_read",
                 "linear_task_update",
                 "linear_issue_create",
                 "create_pull_request",
                 "handoff"
               ]
             }
           }

    assert response["contentItems"] == [
             %{
               "type" => "inputText",
               "text" => response["output"]
             }
           ]
  end

  test "create_pull_request is restricted to implementation and passes Codex content to the backend" do
    issue = %Issue{id: "issue-1", identifier: "SYM-1", branch_name: "feature/sym-1"}
    payload = %{"title" => "SYM-1: Ship", "body" => @valid_body}

    response =
      DynamicTool.execute("create_pull_request", payload,
        issue: issue,
        profile: "implementation",
        session_id: "thread-1-turn-1",
        run_id: "run-pull-request-success",
        audit_recorder: &PanelRecorder.record/2,
        pull_request_proof_secret: "proof-secret",
        pull_request_creator: fn ^issue, rendered, _opts ->
          assert rendered == %{title: payload["title"], body: payload["body"]}

          {:ok,
           %{
             url: "https://github.com/acme/app/pull/1",
             repository: "acme/app",
             base: "main",
             head: "feature/sym-1",
             head_oid: String.duplicate("a", 40),
             source: :gh
           }}
        end
      )

    assert response["success"]
    result = Jason.decode!(response["output"])

    expected_proof =
      :crypto.mac(
        :hmac,
        :sha256,
        "proof-secret",
        "thread-1-turn-1" <> <<0>> <> "https://github.com/acme/app/pull/1"
      )
      |> Base.url_encode64(padding: false)

    assert result["url"] == "https://github.com/acme/app/pull/1"
    assert result["completion_proof"] == expected_proof

    rejected =
      DynamicTool.execute("create_pull_request", payload,
        issue: issue,
        profile: "refinement",
        session_id: "thread-1-turn-2",
        run_id: "run-pull-request-policy",
        audit_recorder: &PanelRecorder.record/2,
        pull_request_proof_secret: "proof-secret"
      )

    assert rejected["success"] == false
    assert rejected["output"] =~ "not allowed"

    events = FakePersistence.list_events(event_type: "linear.tool_call")
    assert Enum.count(events, &(&1.payload.tool == "create_pull_request")) == 2

    success_event = Enum.find(events, &(&1.run_id == "run-pull-request-success"))
    assert success_event.payload.status == "success"
    assert success_event.payload.result["url"] == "https://github.com/acme/app/pull/1"
    assert success_event.payload.result["repository"] == "acme/app"
    assert success_event.payload.result["head"] == "feature/sym-1"
    refute inspect(success_event.payload) =~ "completion_proof"
    refute inspect(success_event.payload) =~ "proof-secret"

    failure_event = Enum.find(events, &(&1.run_id == "run-pull-request-policy"))
    assert failure_event.payload.status == "failure"
    assert failure_event.payload.error.class == "pull_request_not_allowed"
  end

  test "handoff accepts only the pull request created by the current session" do
    created = %{url: "https://github.com/acme/app/pull/1", completion_proof: "session-proof"}

    payload = %{
      "comment" => "  Shipped and verified.  ",
      "result" => %{"outcome" => "shipped", "validation" => "make all"},
      "references" => %{
        "branch" => " feature/sym-1 ",
        "commit" => " abc123 ",
        "pr_url" => created.url,
        "pr_proof" => created.completion_proof
      }
    }

    response =
      DynamicTool.execute("handoff", payload,
        profile: "implementation",
        run_id: "run-handoff-success",
        session_id: "thread-1-turn-3",
        audit_recorder: &PanelRecorder.record/2,
        pull_request_result: fn -> created end,
        handoff_submitter: fn submitted ->
          send(self(), {:handoff, submitted})
          :ok
        end
      )

    assert response["success"]
    assert Jason.decode!(response["output"]) == %{"accepted" => true, "linear_updated" => false}
    assert_receive {:handoff, submitted}
    assert submitted["comment"] == "Shipped and verified."
    assert submitted["references"]["branch"] == "feature/sym-1"
    assert submitted["references"]["commit"] == "abc123"

    success_events = FakePersistence.list_events(event_type: "linear.tool_call")
    [success_event] = Enum.filter(success_events, &(&1.payload.tool == "handoff"))
    assert success_event.payload.status == "success"
    assert success_event.payload.result == %{"accepted" => true, "linear_updated" => false}
    refute inspect(success_event.payload) =~ "session-proof"

    mismatched = put_in(payload, ["references", "pr_proof"], "other-proof")

    rejected =
      DynamicTool.execute("handoff", mismatched,
        profile: "implementation",
        run_id: "run-handoff-proof-mismatch",
        session_id: "thread-1-turn-4",
        audit_recorder: &PanelRecorder.record/2,
        pull_request_result: fn -> created end
      )

    assert rejected["success"] == false
    assert rejected["output"] =~ "create_pull_request"

    [failure_event] =
      FakePersistence.list_events(event_type: "linear.tool_call")
      |> Enum.filter(&(&1.run_id == "run-handoff-proof-mismatch"))

    assert failure_event.payload.status == "failure"
    assert failure_event.payload.error.class == "pull_request_proof_mismatch"
    refute inspect(failure_event.payload) =~ "other-proof"
  end

  test "handoff reports stable field paths for missing and empty values" do
    valid = %{
      "comment" => "done",
      "result" => %{"validation" => "green"},
      "references" => %{
        "branch" => "feature/sym-1",
        "commit" => "abc123",
        "pr_url" => "https://github.com/acme/app/pull/1",
        "pr_proof" => "proof"
      }
    }

    cases = [
      {Map.delete(valid, "comment"), "handoff.comment"},
      {Map.put(valid, "comment", "  "), "handoff.comment"},
      {Map.delete(valid, "result"), "handoff.result"},
      {Map.put(valid, "result", %{}), "handoff.result"},
      {Map.delete(valid, "references"), "handoff.references"},
      {put_in(valid, ["references", "branch"], ""), "handoff.references.branch"},
      {put_in(valid, ["references", "commit"], ""), "handoff.references.commit"},
      {Map.put(valid, "references", Map.delete(valid["references"], "pr_url")), "handoff.references.pr_url"},
      {Map.put(valid, "references", Map.delete(valid["references"], "pr_proof")), "handoff.references.pr_proof"}
    ]

    for {payload, field} <- cases do
      response = DynamicTool.execute("handoff", payload, profile: "implementation")
      assert response["success"] == false
      assert response["output"] =~ field
    end

    rejected = DynamicTool.execute("handoff", valid, profile: "refinement")
    assert rejected["success"] == false
    assert rejected["output"] =~ "only available to implementation"
  end

  test "linear_issue_create is restricted to nap and day dreaming profiles" do
    payload = %{
      "title" => "Code/doc drift",
      "problem" => "Docs mention a missing surface.",
      "evidence" => "README says X but code exposes Y.",
      "why_it_matters" => "Operators get wrong guidance.",
      "suggested_direction" => "Align docs with runtime.",
      "category" => "documentation drift"
    }

    response =
      DynamicTool.execute("linear_issue_create", payload,
        profile: "nap",
        issue_creator: fn created_payload -> {:ok, Map.put(created_payload, "identifier", "CCR-10")} end
      )

    assert response["success"] == true
    assert Jason.decode!(response["output"])["identifier"] == "CCR-10"

    rejected =
      DynamicTool.execute("linear_issue_create", payload,
        profile: "implementation",
        # docs/negative-assertion-audit.md control-flow contract: fail explicitly if this branch is reached.
        issue_creator: fn _payload -> flunk("implementation profile must not create issues") end
      )

    assert rejected["success"] == false
    assert Jason.decode!(rejected["output"])["error"]["message"] =~ "not allowed"
  end

  test "restricted Linear tool calls persist structured success audit events" do
    payload = %{
      "title" => "Code/doc drift",
      "problem" => "Docs mention a missing surface.",
      "evidence" => "README says X but code exposes Y.",
      "why_it_matters" => "Operators get wrong guidance.",
      "suggested_direction" => "Align docs with runtime.",
      "category" => "documentation drift",
      "source_run_id" => "run-operator"
    }

    response =
      DynamicTool.execute("linear_issue_create", payload,
        profile: "nap",
        run_id: "run-operator",
        operator_kind: "nap",
        session_id: "thread-1-turn-1",
        audit_recorder: &PanelRecorder.record/2,
        issue_creator: fn created_payload ->
          {:ok,
           %{
             "id" => "issue-created",
             "identifier" => "CCR-10",
             "title" => created_payload["title"],
             "url" => "https://linear.app/acme/issue/CCR-10",
             "state" => "Backlog"
           }}
        end
      )

    assert response["success"] == true

    [event] = FakePersistence.list_events(event_type: "linear.tool_call")
    assert event.run_id == "run-operator"
    assert event.payload.tool == "linear_issue_create"
    assert event.payload.status == "success"
    assert event.payload.profile == "nap"
    assert event.payload.operator_kind == "nap"
    assert event.payload.session_id == "thread-1-turn-1"
    assert event.payload.arguments["title"] == "Code/doc drift"
    assert event.payload.result["identifier"] == "CCR-10"
    assert event.payload.result["url"] == "https://linear.app/acme/issue/CCR-10"
  end

  test "restricted Linear tool calls persist structured failure audit events" do
    response =
      DynamicTool.execute("linear_issue_create", %{"title" => "Incomplete"},
        profile: "day_dreaming",
        run_id: "run-day-dreaming",
        operator_kind: "day_dreaming",
        audit_recorder: &PanelRecorder.record/2
      )

    assert response["success"] == false

    [event] = FakePersistence.list_events(event_type: "linear.tool_call")
    assert event.run_id == "run-day-dreaming"
    assert event.payload.tool == "linear_issue_create"
    assert event.payload.status == "failure"
    assert event.payload.profile == "day_dreaming"
    assert event.payload.error.class == "invalid_issue_create_payload"
    assert event.payload.error.code == "invalid_issue_create_payload"
    assert event.payload.error.retryable == false
    assert event.payload.error.message =~ "requires non-empty"
    assert event.payload.arguments["title"] == "Incomplete"
  end

  test "typed audit classification is independent of human message wording" do
    for message <- ["first wording", "completely different wording"] do
      response = %{
        "success" => false,
        "output" =>
          Jason.encode!(%{
            "error" => %{
              "code" => "linear_transport_failed",
              "retryable" => true,
              "message" => message
            }
          })
      }

      assert :ok =
               LinearToolAudit.record("linear_task_read", %{}, response, audit_recorder: &PanelRecorder.record/2)
    end

    errors =
      FakePersistence.list_events(event_type: "linear.tool_call")
      |> Enum.map(& &1.payload.error)

    assert Enum.map(errors, & &1.class) == ["linear_transport_failed", "linear_transport_failed"]
    assert Enum.map(errors, & &1.retryable) == [true, true]
    assert errors |> Enum.map(& &1.message) |> Enum.uniq() |> length() == 2
  end

  test "missing workflow profile is captured as a stable Linear tool failure class" do
    payload = %{
      "title" => "Profile missing",
      "problem" => "Synthetic operator state cannot resolve a workflow profile.",
      "evidence" => "The issue state is Nap.",
      "why_it_matters" => "Tool policy cannot decide whether creation is allowed.",
      "suggested_direction" => "Pass explicit operator profile.",
      "category" => "runtime"
    }

    response =
      DynamicTool.execute("linear_issue_create", payload,
        run_id: "run-missing-profile",
        operator_kind: "nap",
        audit_recorder: &PanelRecorder.record/2,
        issue: %Issue{id: "operator-nap", identifier: "NAP-1", state: "Nap"}
      )

    assert response["success"] == false

    [event] = FakePersistence.list_events(event_type: "linear.tool_call")
    assert event.run_id == "run-missing-profile"
    assert event.issue_identifier == "NAP-1"
    assert event.payload.error.class == "workflow_profile_unavailable"
    assert event.payload.error.message == "Workflow profile is unavailable for this Codex session."
  end

  test "linear_issue_create default path resolves project team backlog state and creates issue" do
    payload = %{
      "title" => "Add missing operator cue",
      "problem" => "The UI does not show the next action.",
      "evidence" => "Settings validation can fail without a nearby action.",
      "why_it_matters" => "Operators cannot recover quickly.",
      "suggested_direction" => "Show a targeted setup action.",
      "category" => "operator UX",
      "source_run_id" => "operator-nap-1"
    }

    response =
      DynamicTool.execute("linear_issue_create", payload,
        profile: "nap",
        graphql: fn query, variables ->
          cond do
            query =~ "SymphonyLinearIssueCreateContext" ->
              assert variables == %{"projectSlug" => "project"}

              {:ok,
               %{
                 "data" => %{
                   "projects" => %{
                     "nodes" => [
                       %{
                         "id" => "project-id",
                         "teams" => %{
                           "nodes" => [
                             %{"id" => "team-id", "states" => %{"nodes" => [%{"id" => "state-backlog", "name" => "Backlog"}]}}
                           ]
                         }
                       }
                     ]
                   }
                 }
               }}

            query =~ "SymphonyLinearIssueCreate" ->
              assert %{"input" => input} = variables
              assert input["projectId"] == "project-id"
              assert input["teamId"] == "team-id"
              assert input["stateId"] == "state-backlog"
              assert input["description"] =~ "Source run"

              {:ok,
               %{
                 "data" => %{
                   "issueCreate" => %{
                     "success" => true,
                     "issue" => %{
                       "id" => "issue-id",
                       "identifier" => "CCR-99",
                       "title" => payload["title"],
                       "url" => "https://linear.app/issue/CCR-99",
                       "state" => %{"name" => "Backlog"}
                     }
                   }
                 }
               }}
          end
        end
      )

    assert response["success"] == true

    assert Jason.decode!(response["output"]) == %{
             "id" => "issue-id",
             "identifier" => "CCR-99",
             "title" => payload["title"],
             "url" => "https://linear.app/issue/CCR-99",
             "state" => "Backlog"
           }
  end

  test "linear_task_read normalizes defaults and returns reader output" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "linear_task_read",
        %{},
        task_reader: fn payload ->
          send(test_pid, {:task_reader_called, payload})
          {:ok, %{"issue" => %{"id" => "issue-1"}}}
        end
      )

    assert_received {:task_reader_called, %{"include_activity" => true, "activity_limit" => 50, "since" => nil}}
    assert response["success"] == true
    assert Jason.decode!(response["output"]) == %{"issue" => %{"id" => "issue-1"}}
  end

  test "linear_task_read uses worker-provided allowed updates" do
    allowed_updates = %{"comment" => true, "target_states" => ["Ready to Merge"]}

    response =
      DynamicTool.execute(
        "linear_task_read",
        %{},
        issue: %Issue{id: "issue-1"},
        profile: "implementation",
        allowed_updates: allowed_updates,
        graphql: fn _query, _variables ->
          {:ok, %{"data" => %{"issue" => %{"id" => "issue-1"}}}}
        end
      )

    assert response["success"]
    assert Jason.decode!(response["output"])["workflow"]["allowed_updates"] == allowed_updates
  end

  test "linear_task_read validates activity arguments" do
    # docs/negative-assertion-audit.md control-flow contract: fail explicitly if this branch is reached.
    response =
      DynamicTool.execute("linear_task_read", %{"include_activity" => "yes"}, task_reader: fn _payload -> flunk("reader should not be called") end)

    assert response["success"] == false
    assert Jason.decode!(response["output"])["error"]["message"] =~ "include_activity"

    # docs/negative-assertion-audit.md control-flow contract: fail explicitly if this branch is reached.
    response =
      DynamicTool.execute("linear_task_read", %{"activity_limit" => 101}, task_reader: fn _payload -> flunk("reader should not be called") end)

    assert response["success"] == false
    assert Jason.decode!(response["output"])["error"]["message"] =~ "activity_limit"
  end

  test "linear_task_update normalizes update payload and returns updater output" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "linear_task_update",
        %{
          "comment" => "Ready for review",
          "target_state" => "Ready to Merge",
          "result" => %{"tests" => "green"}
        },
        task_updater: fn payload ->
          send(test_pid, {:task_updater_called, payload})
          {:ok, %{"ok" => true}}
        end
      )

    assert_received {:task_updater_called,
                     %{
                       "comment" => "Ready for review",
                       "target_state" => "Ready to Merge",
                       "result" => %{"tests" => "green"}
                     }}

    assert response["success"] == true
    assert Jason.decode!(response["output"]) == %{"ok" => true}
  end

  test "worker-style completion update succeeds without workflow configuration" do
    snapshot_key = {WorkflowStore, :published_snapshot}
    previous_snapshot = :persistent_term.get(snapshot_key, :missing)

    :persistent_term.put(snapshot_key, %{
      workflows: %{},
      default_project_id: nil,
      source: %{type: :error, reason: :repo_unavailable},
      generation: 0
    })

    on_exit(fn ->
      case previous_snapshot do
        :missing -> :persistent_term.erase(snapshot_key)
        snapshot -> :persistent_term.put(snapshot_key, snapshot)
      end
    end)

    issue = %Issue{id: "worker-issue-1", identifier: "SYM-69"}
    session_id = "worker-thread-turn"
    proof_secret = "worker-proof-secret"
    pr_url = "https://github.com/acme/app/pull/69"

    proof =
      :crypto.mac(:hmac, :sha256, proof_secret, session_id <> <<0>> <> pr_url)
      |> Base.url_encode64(padding: false)

    response =
      DynamicTool.execute(
        "linear_task_update",
        %{
          "target_state" => "Ready to Merge",
          "comment" => "Completed: worker regression test",
          "result" => %{"validation" => "green"},
          "references" => %{
            "branch" => "feature/sym-69",
            "commit" => "abc123",
            "pr_url" => pr_url,
            "pr_proof" => proof
          }
        },
        issue: issue,
        profile: "implementation",
        session_id: session_id,
        pull_request_proof_secret: proof_secret,
        graphql: fn query, _variables ->
          cond do
            query =~ "SymphonyLinearIssueTeamStates" ->
              {:ok,
               %{
                 "data" => %{
                   "issue" => %{
                     "team" => %{
                       "states" => %{
                         "nodes" => [%{"id" => "state-ready", "name" => "Ready to Merge"}]
                       }
                     }
                   }
                 }
               }}

            query =~ "SymphonyLinearTaskIssueUpdate" ->
              {:ok, %{"data" => %{"issueUpdate" => %{"success" => true}}}}

            query =~ "SymphonyLinearTaskCommentCreate" ->
              {:ok, %{"data" => %{"commentCreate" => %{"success" => true}}}}

            query =~ "SymphonyLinearTaskAttachmentCreate" ->
              {:ok, %{"data" => %{"attachmentCreate" => %{"success" => true}}}}
          end
        end
      )

    assert response["success"]
    assert Jason.decode!(response["output"])["requested_state"] == "Ready to Merge"
  end

  test "linear_task_update rejects empty and invalid update payloads" do
    # docs/negative-assertion-audit.md control-flow contract: fail explicitly if this branch is reached.
    response =
      DynamicTool.execute("linear_task_update", %{}, task_updater: fn _payload -> flunk("updater should not be called") end)

    assert response["success"] == false
    assert Jason.decode!(response["output"])["error"]["message"] =~ "requires at least one"

    # docs/negative-assertion-audit.md control-flow contract: fail explicitly if this branch is reached.
    response =
      DynamicTool.execute("linear_task_update", %{"references" => ["bad"]}, task_updater: fn _payload -> flunk("updater should not be called") end)

    assert response["success"] == false
    assert Jason.decode!(response["output"])["error"]["message"] =~ "references"
  end

  test "linear_task_update reports unavailable default task context" do
    response = DynamicTool.execute("linear_task_update", %{"comment" => "hello"})

    assert response["success"] == false

    assert Jason.decode!(response["output"]) == %{
             "error" => %{
               "code" => "linear_context_unavailable",
               "expected_shape" => "successful tool result or typed error envelope",
               "location" => "SymphonyElixir.Codex.DynamicTool",
               "retryable" => false,
               "message" => "Linear task context is unavailable for this Codex session.",
               "offending_value" => "linear_context_unavailable",
               "operation" => "execute_dynamic_tool"
             }
           }
  end

  test "linear_task_update links concrete reference URLs to the current issue" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "linear_task_update",
        %{
          "references" => %{
            "latest_human_comment_id" => "comment-1",
            "pr_url" => "https://github.com/acme/app/pull/12",
            "urls" => [
              "https://github.com/acme/app/pull/12",
              "https://github.com/acme/app/tree/codex/MT-1"
            ]
          },
          "result" => %{
            "commit_url" => "https://github.com/acme/app/commit/abc123",
            "commit" => "abc123"
          }
        },
        issue: %Issue{id: "issue-1"},
        profile: "implementation",
        graphql: fn query, variables ->
          cond do
            query =~ "attachmentCreate" ->
              send(test_pid, {:attachment_linked, variables["input"]})

              {:ok,
               %{
                 "data" => %{
                   "attachmentCreate" => %{
                     "success" => true,
                     "attachment" => %{
                       "id" => "attachment-#{System.unique_integer([:positive])}",
                       "title" => variables["input"]["title"]
                     }
                   }
                 }
               }}

            query =~ "commentCreate" ->
              {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "comment-2"}}}}}

            true ->
              # docs/negative-assertion-audit.md control-flow contract: fail explicitly if this branch is reached.
              flunk("unexpected graphql call")
          end
        end
      )

    assert response["success"] == true

    assert_received {:attachment_linked,
                     %{
                       "issueId" => "issue-1",
                       "title" => "Pull Request",
                       "url" => "https://github.com/acme/app/pull/12"
                     }}

    assert_received {:attachment_linked,
                     %{
                       "issueId" => "issue-1",
                       "title" => "Reference",
                       "url" => "https://github.com/acme/app/tree/codex/MT-1"
                     }}

    assert_received {:attachment_linked,
                     %{
                       "issueId" => "issue-1",
                       "title" => "Commit",
                       "url" => "https://github.com/acme/app/commit/abc123"
                     }}

    refute_received {:attachment_linked, %{"url" => "abc123"}}

    output = Jason.decode!(response["output"])
    assert length(output["reference_links"]) == 3
    assert output["issue_update"] == nil
  end

  test "linear_task_update keeps non-url references as metadata without linking" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "linear_task_update",
        %{"references" => %{"latest_human_comment_id" => "comment-1", "branch" => "codex/MT-1"}},
        issue: %Issue{id: "issue-1"},
        profile: "implementation",
        graphql: fn query, _variables ->
          if query =~ "attachmentCreate" do
            send(test_pid, :attachment_linked)
            # docs/negative-assertion-audit.md control-flow contract: fail explicitly if this branch is reached.
            flunk("attachment should not be linked")
          else
            {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "comment-2"}}}}}
          end
        end
      )

    assert response["success"] == true
    assert Jason.decode!(response["output"])["reference_links"] == []
    refute_received :attachment_linked
  end

  test "linear_task_update reports attachment link failures" do
    response =
      DynamicTool.execute(
        "linear_task_update",
        %{"references" => %{"pr_url" => "https://github.com/acme/app/pull/12"}},
        issue: %Issue{id: "issue-1"},
        profile: "implementation",
        graphql: fn _query, _variables ->
          {:ok, %{"errors" => [%{"message" => "attachment failed"}]}}
        end
      )

    assert response["success"] == false
    error = Jason.decode!(response["output"])["error"]
    assert error["message"] == "Restricted Linear task tool execution failed."
    assert error["reason"] =~ "linear_attachment_link_failed"
  end

  test "refinement completion reports all quality violations before issue updates" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "linear_task_update",
        %{
          "description" => "## Goal\nTBD\n\n## Open questions\n- Who owns this?",
          "target_state" => " needs refinement review "
        },
        issue: %Issue{id: "issue-1"},
        profile: "refinement",
        graphql: fn query, variables ->
          send(test_pid, {:graphql, query, variables})

          if query =~ "SymphonyLinearTaskCommentCreate" do
            {:ok, %{"data" => %{"commentCreate" => %{"success" => true}}}}
          else
            # docs/negative-assertion-audit.md control-flow contract: fail explicitly if this branch is reached.
            flunk("quality gate must run before issue or state lookup writes")
          end
        end
      )

    assert response["success"] == false
    error = Jason.decode!(response["output"])["error"]
    assert error["code"] == "refinement_quality_gate_failed"

    assert Enum.map(error["missing"], & &1["code"]) == [
             "missing_required_section",
             "missing_required_section",
             "missing_required_section",
             "missing_required_section",
             "missing_required_section",
             "ambiguous_marker",
             "unresolved_questions",
             "missing_testable_acceptance"
           ]

    assert_received {:graphql, comment_query, %{"body" => body, "issueId" => "issue-1"}}
    assert comment_query =~ "SymphonyLinearTaskCommentCreate"
    assert body =~ "`missing_required_section`"
    assert body =~ "`ambiguous_marker`"
    assert body =~ "`unresolved_questions`"
    assert body =~ "`missing_testable_acceptance`"
    refute_received {:graphql, _, _}
  end

  test "refinement quality comment failures remain typed Linear errors" do
    response =
      DynamicTool.execute(
        "linear_task_update",
        %{"target_state" => "Needs Refinement Review"},
        issue: %Issue{id: "issue-1"},
        profile: "refinement",
        graphql: fn query, _variables ->
          assert query =~ "SymphonyLinearTaskCommentCreate"
          {:error, :timeout}
        end
      )

    assert response["success"] == false
    error = Jason.decode!(response["output"])["error"]
    assert error["message"] == "Restricted Linear task tool execution failed."
    assert error["reason"] =~ "linear_comment_create_failed"
    assert error["reason"] =~ "timeout"
  end

  test "valid refinement completion updates description and review state" do
    test_pid = self()
    description = valid_refinement_description()

    response =
      DynamicTool.execute(
        "linear_task_update",
        %{"description" => description, "target_state" => "Needs Refinement Review"},
        issue: %Issue{id: "issue-1"},
        profile: "refinement",
        refinement_description_limits: default_description_limits(),
        graphql: fn query, variables ->
          send(test_pid, {:graphql, query, variables})

          cond do
            query =~ "SymphonyLinearIssueTeamStates" ->
              {:ok,
               %{
                 "data" => %{
                   "issue" => %{
                     "team" => %{
                       "states" => %{
                         "nodes" => [
                           %{"id" => "review-state", "name" => "Needs Refinement Review"}
                         ]
                       }
                     }
                   }
                 }
               }}

            query =~ "SymphonyLinearTaskIssueUpdate" ->
              {:ok, %{"data" => %{"issueUpdate" => %{"success" => true}}}}

            true ->
              # docs/negative-assertion-audit.md control-flow contract: fail explicitly if this branch is reached.
              flunk("unexpected GraphQL operation")
          end
        end
      )

    assert response["success"]

    assert_received {:graphql, state_query, %{"id" => "issue-1"}}
    assert state_query =~ "SymphonyLinearIssueTeamStates"

    assert_received {:graphql, update_query,
                     %{
                       "id" => "issue-1",
                       "input" => %{
                         "description" => ^description,
                         "stateId" => "review-state"
                       }
                     }}

    assert update_query =~ "SymphonyLinearTaskIssueUpdate"
  end

  test "refinement completion measures the current description and appends one advisory" do
    test_pid = self()
    description = valid_refinement_description() <> String.duplicate("猫", 12_000)
    issue = %Issue{id: "issue-1", identifier: "SYM-1", description: description, labels: []}

    response =
      DynamicTool.execute(
        "linear_task_update",
        %{"comment" => "Ready for review.", "target_state" => "Needs Refinement Review"},
        issue: issue,
        profile: "refinement",
        refinement_description_limits: default_description_limits(),
        graphql: fn query, variables ->
          send(test_pid, {:graphql, query, variables})

          cond do
            query =~ "SymphonyLinearIssueTeamStates" ->
              {:ok,
               %{
                 "data" => %{
                   "issue" => %{
                     "team" => %{
                       "states" => %{
                         "nodes" => [
                           %{"id" => "review-state", "name" => "Needs Refinement Review"}
                         ]
                       }
                     }
                   }
                 }
               }}

            query =~ "SymphonyLinearTaskIssueUpdate" ->
              {:ok, %{"data" => %{"issueUpdate" => %{"success" => true}}}}

            query =~ "SymphonyLinearTaskCommentCreate" ->
              {:ok, %{"data" => %{"commentCreate" => %{"success" => true}}}}
          end
        end
      )

    assert response["success"]
    assert_received {:graphql, _, %{"body" => body, "issueId" => "issue-1"}}
    assert body =~ "Ready for review."
    assert body =~ "this advisory does not block refinement"
    assert length(Regex.scan(~r/Description size:/, body)) == 1

    assert [event] = FakePersistence.list_events(event_type: "refinement.description_measurement")
    assert event.payload.characters == String.length(description)
    assert event.payload.over_limit
    assert event.payload.character_limit == 12_000
  end

  test "quality gate does not affect intermediate refinement or implementation updates" do
    for profile <- ["refinement", "implementation"] do
      response =
        DynamicTool.execute(
          "linear_task_update",
          %{"description" => "TBD"},
          issue: %Issue{id: "issue-1"},
          profile: profile,
          graphql: fn query, variables ->
            assert query =~ "SymphonyLinearTaskIssueUpdate"
            assert variables["input"]["description"] == "TBD"
            {:ok, %{"data" => %{"issueUpdate" => %{"success" => true}}}}
          end
        )

      assert response["success"]
    end
  end

  defp valid_refinement_description do
    """
    ## Goal
    Ship the gate.

    ## Owning design docs
    - `docs/codex-linear-task-refinement-workflow-design.md` — update required: yes

    Change classification: behavior/architecture
    Design sync: required

    ## Scope
    Update docs/codex-linear-task-refinement-workflow-design.md and validate refinement output.

    ## Out of scope
    Semantic review.

    ## Acceptance criteria
    - docs/codex-linear-task-refinement-workflow-design.md documents the gate and invalid output is rejected.

    ## Validation
    Run unit tests.
    """
  end

  defp default_description_limits do
    %{"characters" => 12_000, "lines" => 400, "label_overrides" => %{}}
  end
end
