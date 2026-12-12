defmodule SymphonyElixir.GitHub.PullRequestTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.GitHub.PullRequest, as: GitHubPullRequest
  alias SymphonyElixir.Linear.Issue

  @valid_body Path.expand("../fixtures/pull_request_body.md", __DIR__) |> File.read!()

  defmodule PullRequest do
    @valid_body Path.expand("../fixtures/pull_request_body.md", __DIR__) |> File.read!()

    def ensure_open(issue, project, opts) do
      GitHubPullRequest.ensure_open(issue, project, rendered(), opts)
    end

    defp rendered do
      %{
        title: "SYM-1: Ship PR handoff",
        body: @valid_body
      }
    end
  end

  test "loads immutable pull request review context through gh" do
    runner = fn _executable, args, _timeout_ms ->
      case args do
        ["auth", "status"] ->
          {"authenticated", 0}

        ["pr", "view" | _rest] ->
          {Jason.encode!(%{
             "state" => "OPEN",
             "url" => "https://github.com/acme/app/pull/12",
             "title" => "Review",
             "body" => "tests",
             "baseRefOid" => String.duplicate("b", 40),
             "headRefOid" => String.duplicate("a", 40)
           }), 0}

        ["pr", "diff" | _rest] ->
          {"diff --git a/lib/a.ex b/lib/a.ex", 0}
      end
    end

    job = %{pr_url: "https://github.com/acme/app/pull/12", repository: "acme/app"}

    assert {:ok, context} =
             GitHubPullRequest.review_context(job,
               gh_executable: "/opt/bin/gh",
               command_runner: runner
             )

    assert context["head_oid"] == String.duplicate("a", 40)
    assert context["base_oid"] == String.duplicate("b", 40)
    assert context["diff"] =~ "diff --git"
  end

  test "rejects incomplete or malformed review context" do
    job = %{pr_url: "https://github.com/acme/app/pull/12", repository: "acme/app"}

    for {view_result, expected} <- [
          {Jason.encode!([]), {:github_cli_invalid_review_context, "[]"}},
          {"not-json", :invalid_json}
        ] do
      runner = fn _executable, args, _timeout_ms ->
        case args do
          ["auth", "status"] -> {"authenticated", 0}
          ["pr", "view" | _rest] -> {view_result, 0}
        end
      end

      result =
        GitHubPullRequest.review_context(job,
          gh_executable: "/opt/bin/gh",
          command_runner: runner
        )

      case expected do
        :invalid_json -> assert {:error, {:github_cli_invalid_json, _message}} = result
        reason -> assert {:error, ^reason} = result
      end
    end
  end

  test "propagates authenticated review metadata and diff command failures" do
    job = %{pr_url: "https://github.com/acme/app/pull/12", repository: "acme/app"}

    metadata =
      Jason.encode!(%{
        "state" => "OPEN",
        "url" => job.pr_url,
        "title" => "Review",
        "body" => "tests",
        "baseRefOid" => String.duplicate("b", 40),
        "headRefOid" => String.duplicate("a", 40)
      })

    for {failed_command, expected} <- [
          {:auth, {:github_cli_auth_failed, {:github_command_failed, ["auth", "status"], 1, "login required"}}},
          {:view, {:github_command_failed, ["pr", "view", job.pr_url, "--repo", job.repository, "--json", "state,url,title,body,baseRefOid,headRefOid"], 1, "view failed"}},
          {:diff, {:github_command_failed, ["pr", "diff", job.pr_url, "--repo", job.repository], 1, "diff failed"}}
        ] do
      runner = fn _executable, args, _timeout_ms ->
        case {failed_command, args} do
          {:auth, ["auth", "status"]} -> {"login required", 1}
          {_command, ["auth", "status"]} -> {"authenticated", 0}
          {:view, ["pr", "view" | _rest]} -> {"view failed", 1}
          {_command, ["pr", "view" | _rest]} -> {metadata, 0}
          {:diff, ["pr", "diff" | _rest]} -> {"diff failed", 1}
        end
      end

      assert {:error, ^expected} =
               GitHubPullRequest.review_context(job,
                 gh_executable: "/opt/bin/gh",
                 command_runner: runner
               )
    end

    assert {:error, :gh_not_found} = GitHubPullRequest.review_context(job, gh_executable: nil)
  end

  test "reuses an existing open pull request with the completed contract fixture" do
    runner = fn _executable, args, _timeout_ms ->
      send(self(), {:gh, args})

      case args do
        ["auth", "status"] -> {"authenticated", 0}
        ["repo", "view", "acme/app", "--json", "nameWithOwner"] -> {Jason.encode!(%{"nameWithOwner" => "acme/app"}), 0}
        ["api", "--method", "GET", _path] -> {"{}", 0}
        ["pr", "list" | _rest] -> {Jason.encode!([gh_pull_request("OPEN")]), 0}
      end
    end

    assert {:ok,
            %{
              url: "https://github.com/acme/app/pull/12",
              repository: "acme/app",
              base: "main",
              head: "feature/sym-1",
              source: :gh
            }} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: runner
             )

    refute_received {:gh, ["pr", "create" | _rest]}
  end

  test "recovery reuses only the original PR and leaves missing or changed targets untouched" do
    url = "https://github.com/acme/app/pull/12"

    for {pulls, expected} <- [
          {[], :changed},
          {[gh_pull_request("OPEN")], :same},
          {[gh_pull_request("CLOSED")], :changed},
          {[Map.put(gh_pull_request("OPEN"), "url", url <> "3")], :changed}
        ] do
      runner = fn _executable, args, _timeout ->
        case args do
          ["auth", "status"] -> {"authenticated", 0}
          ["repo", "view" | _] -> {Jason.encode!(%{"nameWithOwner" => "acme/app"}), 0}
          ["api", "--method", "GET", _] -> {"{}", 0}
          ["pr", "list" | _] -> {Jason.encode!(pulls), 0}
        end
      end

      opts = [recovery_url: url, gh_executable: "gh", token: nil, command_runner: runner]
      result = PullRequest.ensure_open(issue(), project(), opts)

      case expected do
        :same -> assert {:ok, %{url: ^url}} = result
        :changed -> assert result == {:error, {:pull_request_conflict, :recovery_target_changed, url}}
      end
    end
  end

  test "reports only definitive gh merge conflicts for the exact open pull request" do
    runner = fn _executable, args, _timeout_ms ->
      case args do
        ["auth", "status"] ->
          {"authenticated", 0}

        ["pr", "list" | _rest] ->
          pull_request = Map.put(gh_pull_request("OPEN"), "mergeStateStatus", "CONFLICTING")
          {Jason.encode!([pull_request]), 0}
      end
    end

    assert {:ok, %{conflicting: true, raw_status: "CONFLICTING", source: :gh}} =
             GitHubPullRequest.mergeability(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: runner
             )
  end

  test "reports a missing open pull request as non-conflicting" do
    runner = fn _executable, args, _timeout_ms ->
      case args do
        ["auth", "status"] -> {"authenticated", 0}
        ["pr", "list" | _rest] -> {"[]", 0}
      end
    end

    assert {:ok, nil} =
             GitHubPullRequest.mergeability(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: runner
             )
  end

  test "returns typed mergeability failures when gh cannot provide a list" do
    invalid_list = fn _executable, args, _timeout_ms ->
      case args do
        ["auth", "status"] -> {"authenticated", 0}
        ["pr", "list" | _rest] -> {"{}", 0}
      end
    end

    assert {:error, {:github_cli_unusable, {:github_cli_invalid_pull_request_response, "%{}"}}} =
             GitHubPullRequest.mergeability(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: invalid_list
             )

    malformed_json = fn _executable, args, _timeout_ms ->
      case args do
        ["auth", "status"] -> {"authenticated", 0}
        ["pr", "list" | _rest] -> {"not-json", 0}
      end
    end

    assert {:error, {:github_cli_unusable, {:github_cli_invalid_json, _message}}} =
             GitHubPullRequest.mergeability(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: malformed_json
             )

    assert {:error, {:github_auth_unavailable, :gh_not_found, ["GH_TOKEN", "GITHUB_TOKEN"]}} =
             GitHubPullRequest.mergeability(issue(), project(), gh_executable: nil, token: nil)
  end

  test "classifies exact REST dirty and unknown mergeability states" do
    for {status, conflicting?} <- [{"dirty", true}, {"unknown", false}] do
      http_request = fn :get, url, _headers, _body, _timeout_ms ->
        cond do
          String.contains?(url, "/pulls?") ->
            {:ok, %{status: 200, body: [rest_pull_request()]}}

          String.ends_with?(url, "/pulls/12") ->
            {:ok, %{status: 200, body: %{"mergeable_state" => status}}}
        end
      end

      assert {:ok, %{conflicting: ^conflicting?, raw_status: ^status, source: :rest}} =
               GitHubPullRequest.mergeability(issue(), project(),
                 gh_executable: nil,
                 token: "token",
                 http_request: http_request
               )
    end
  end

  test "creates the exact pull request with the completed contract fixture" do
    {:ok, calls} = Agent.start_link(fn -> 0 end)
    test_pid = self()

    runner = fn _executable, args, _timeout_ms ->
      send(test_pid, {:gh, args})

      case args do
        ["auth", "status"] ->
          {"authenticated", 0}

        ["repo", "view", "acme/app", "--json", "nameWithOwner"] ->
          {Jason.encode!(%{"nameWithOwner" => "Acme/App"}), 0}

        ["api", "--method", "GET", _path] ->
          {"{}", 0}

        ["pr", "list" | _rest] ->
          count = Agent.get_and_update(calls, &{&1, &1 + 1})
          if count == 0, do: {"[]", 0}, else: {Jason.encode!([gh_pull_request("OPEN")]), 0}

        ["pr", "create" | _rest] ->
          {"https://github.com/acme/app/pull/12\n", 0}
      end
    end

    assert {:ok, %{url: "https://github.com/acme/app/pull/12", source: :gh}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: runner
             )

    assert_received {:gh, ["pr", "create" | create_args]}
    assert option(create_args, "--repo") == "acme/app"
    assert option(create_args, "--base") == "main"
    assert option(create_args, "--head") == "acme:feature/sym-1"
    assert option(create_args, "--title") == "SYM-1: Ship PR handoff"

    assert option(create_args, "--body") == @valid_body
  end

  test "returns a typed conflict for a closed branch pull request" do
    runner = fn _executable, args, _timeout_ms ->
      case args do
        ["auth", "status"] -> {"authenticated", 0}
        ["repo", "view", "acme/app", "--json", "nameWithOwner"] -> {Jason.encode!(%{"nameWithOwner" => "acme/app"}), 0}
        ["api", "--method", "GET", _path] -> {"{}", 0}
        ["pr", "list" | _rest] -> {Jason.encode!([gh_pull_request("CLOSED")]), 0}
        # docs/negative-assertion-audit.md control-flow contract: fail explicitly if this branch is reached.
        ["pr", "create" | _rest] -> flunk("closed branch PR must not create an ambiguous duplicate")
      end
    end

    assert {:error, {:pull_request_conflict, "closed", "https://github.com/acme/app/pull/12"}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: runner
             )
  end

  test "fails on a mismatched repository identity before branch or PR operations" do
    runner = fn _executable, args, _timeout_ms ->
      case args do
        ["auth", "status"] -> {"authenticated", 0}
        ["repo", "view", "acme/app", "--json", "nameWithOwner"] -> {Jason.encode!(%{"nameWithOwner" => "other/app"}), 0}
        # docs/negative-assertion-audit.md control-flow contract: fail explicitly if this branch is reached.
        _ -> flunk("repository mismatch must stop lookup")
      end
    end

    assert {:error, {:github_repository_mismatch, "acme/app", "other/app"}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: runner
             )
  end

  test "falls back to REST, checks before create, and uses proxy-capable HTTP boundary" do
    {:ok, pull_lookups} = Agent.start_link(fn -> 0 end)
    test_pid = self()

    http_request = fn method, url, headers, body, timeout_ms ->
      send(test_pid, {:http, method, url, headers, body, timeout_ms})

      cond do
        method == :get and String.ends_with?(url, "/repos/acme/app") ->
          {:ok, %{status: 200, body: %{"full_name" => "acme/app"}}}

        method == :get and String.contains?(url, "/branches/feature%2Fsym-1") ->
          {:ok, %{status: 200, body: %{}}}

        method == :get and String.contains?(url, "/pulls?") ->
          count = Agent.get_and_update(pull_lookups, &{&1, &1 + 1})
          body = if count == 0, do: [], else: [rest_pull_request()]
          {:ok, %{status: 200, body: body}}

        method == :post and String.ends_with?(url, "/repos/acme/app/pulls") ->
          {:ok, %{status: 201, body: rest_pull_request()}}
      end
    end

    assert {:ok, %{url: "https://github.com/acme/app/pull/12", source: :rest}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: nil,
               token: "rest-token",
               http_request: http_request
             )

    assert_received {:http, :post, "https://api.github.com/repos/acme/app/pulls", headers,
                     %{
                       "title" => "SYM-1: Ship PR handoff",
                       "head" => "feature/sym-1",
                       "base" => "main",
                       "body" => @valid_body
                     }, 30_000}

    assert {"authorization", "Bearer rest-token"} in headers
    assert Agent.get(pull_lookups, & &1) == 2
  end

  test "REST transport failures redact the fallback token" do
    result =
      PullRequest.ensure_open(issue(), project(),
        gh_executable: nil,
        token: "super-secret-token",
        http_request: fn _method, _url, _headers, _body, _timeout ->
          {:error, {:transport, "super-secret-token"}}
        end
      )

    assert {:error, {:github_http_request_failed, details}} = result
    assert details =~ "[REDACTED]"
    # docs/spec-reliability-security.md redaction boundary: prevent secret disclosure.
    refute details =~ "super-secret-token"
  end

  test "missing branch and missing authentication are typed failures" do
    runner = fn _executable, args, _timeout_ms ->
      case args do
        ["auth", "status"] -> {"authenticated", 0}
        ["repo", "view", "acme/app", "--json", "nameWithOwner"] -> {Jason.encode!(%{"nameWithOwner" => "acme/app"}), 0}
        ["api", "--method", "GET", _path] -> {"HTTP 404: Not Found", 1}
      end
    end

    assert {:error, {:remote_branch_not_found, "feature/sym-1"}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: runner
             )

    assert {:error, {:github_auth_unavailable, :gh_not_found, ["GH_TOKEN", "GITHUB_TOKEN"]}} =
             PullRequest.ensure_open(issue(), project(), gh_executable: nil, token: nil)
  end

  test "validates issue and project identity before contacting GitHub" do
    no_client = [gh_executable: nil, token: nil]

    assert {:error, :missing_issue_identifier} =
             PullRequest.ensure_open(%{issue() | identifier: nil}, project(), no_client)

    assert {:error, {:invalid_issue_identifier, "not-linear"}} =
             PullRequest.ensure_open(%{issue() | identifier: "not-linear"}, project(), no_client)

    assert {:error, :missing_issue_title} =
             GitHubPullRequest.ensure_open(
               issue(),
               project(),
               %{title: "  ", body: "body"},
               no_client
             )

    assert {:error, {:invalid_pull_request_content, %{field: :title, reason: :missing}}} =
             GitHubPullRequest.ensure_open(
               issue(),
               project(),
               %{title: nil, body: "body"},
               no_client
             )

    assert {:error, :invalid_issue_title} =
             GitHubPullRequest.ensure_open(
               issue(),
               project(),
               %{title: "bad\ntitle", body: "body"},
               no_client
             )

    assert {:error, {:invalid_pull_request_content, %{field: :body, reason: :empty}}} =
             GitHubPullRequest.ensure_open(
               issue(),
               project(),
               %{title: "SYM-1: title", body: " "},
               no_client
             )

    assert {:error, {:invalid_pull_request_content, %{field: :body, reason: :missing_section, section: "#### Test Plan"}}} =
             GitHubPullRequest.ensure_open(
               issue(),
               project(),
               %{title: "SYM-1: title", body: "#### Summary\n\n- done\n\nFixes SYM-1"},
               no_client
             )

    assert {:error,
            {:invalid_pull_request_content,
             %{
               field: :body,
               reason: :closing_reference,
               expected_shape: expected_shape
             }}} =
             GitHubPullRequest.ensure_open(
               issue(),
               project(),
               %{
                 title: "SYM-1: title",
                 body: "#### Summary\n\n- done\n\n#### Test Plan\n\n- [x] green\n\nFixes SYM-2"
               },
               no_client
             )

    assert expected_shape == "one final independent `Fixes SYM-1` line"

    assert {:error, :missing_default_branch} =
             PullRequest.ensure_open(issue(), %{repository_url: "https://github.com/acme/app"}, no_client)

    assert {:error, :missing_github_repository} =
             PullRequest.ensure_open(issue(), %{default_branch: "main"}, no_client)

    assert {:error, {:unsupported_repository_host, "gitlab.com"}} =
             PullRequest.ensure_open(
               issue(),
               %{default_branch: "main", repository_url: "https://gitlab.com/acme/app"},
               no_client
             )

    assert {:error, :invalid_github_repository_path} =
             PullRequest.ensure_open(
               issue(),
               %{"default_branch" => "main", "repository_url" => "ssh://git@github.com/acme/nested/app"},
               no_client
             )

    assert {:error, :missing_issue_identifier} =
             GitHubPullRequest.ensure_open(%{issue() | identifier: nil}, project(), %{})

    assert {:error, :missing_linear_branch_name} =
             GitHubPullRequest.mergeability(%{issue() | branch_name: nil}, project())
  end

  test "classifies missing, empty, malformed, and out-of-order body sections" do
    no_client = [gh_executable: nil, token: nil]

    cases = [
      {"Context mentions #### Summary\n\n#### Test Plan\n\n- [ ] green\n\nFixes SYM-1", :missing_section, "#### Summary"},
      {"#### Summary\n\n#### Test Plan\n\n- [ ] green\n\nFixes SYM-1", :empty_section, "#### Summary"},
      {"#### Summary\n\nplain text\n\n#### Test Plan\n\n- [ ] green\n\nFixes SYM-1", :invalid_item_shape, "#### Summary"},
      {"#### Test Plan\n\n- [ ] green\n\n#### Summary\n\n- shipped\n\nFixes SYM-1", :section_order, nil}
    ]

    for {body, reason, section} <- cases do
      assert {:error,
              {:invalid_pull_request_content,
               %{
                 field: :body,
                 reason: ^reason,
                 expected_shape: expected_shape,
                 offending_value: _offending_value
               } = details}} =
               GitHubPullRequest.ensure_open(
                 issue(),
                 project(),
                 %{title: "SYM-1: title", body: body},
                 no_client
               )

      assert is_binary(expected_shape)
      assert details[:section] == section
    end
  end

  test "create_pull_request returns structured PR body contract errors" do
    issue = issue()
    project = project()

    cases = [
      {"#### Test Plan\n\n- [ ] green\n\nFixes SYM-1", "missing_section", "#### Summary"},
      {"#### Summary\n\n#### Test Plan\n\n- [ ] green\n\nFixes SYM-1", "empty_section", "#### Summary"},
      {"#### Summary\n\nplain text\n\n#### Test Plan\n\n- [ ] green\n\nFixes SYM-1", "invalid_item_shape", "#### Summary"},
      {"#### Test Plan\n\n- [ ] green\n\n#### Summary\n\n- shipped\n\nFixes SYM-1", "section_order", nil},
      {"#### Summary\n\n- <!-- todo -->\n\n#### Test Plan\n\n- [ ] green\n\nFixes SYM-1", "placeholder", nil},
      {"#### Summary\n\n- shipped\n\n#### Test Plan\n\n- [ ] green\n\nFixes SYM-2", "closing_reference", nil}
    ]

    for {body, reason, section} <- cases do
      response =
        DynamicTool.execute(
          "create_pull_request",
          %{"title" => "SYM-1: Ship", "body" => body},
          issue: issue,
          profile: "implementation",
          pull_request_creator: fn ^issue, rendered, _opts ->
            GitHubPullRequest.ensure_open(issue, project, rendered,
              gh_executable: nil,
              token: nil
            )
          end
        )

      assert response["success"] == false
      error = Jason.decode!(response["output"])["error"]
      assert error["code"] == "invalid_pull_request_content"
      assert error["field"] == "body"
      assert error["section"] == section
      assert error["reason"] == reason
      assert is_binary(error["expected_shape"])
      assert error["message"] == "Pull request content does not satisfy the repository PR body contract."
    end
  end

  test "rejects pull requests whose backend response lacks an immutable head oid" do
    runner = fn _executable, args, _timeout_ms ->
      case args do
        ["auth", "status"] ->
          {"authenticated", 0}

        ["repo", "view", "acme/app", "--json", "nameWithOwner"] ->
          {Jason.encode!(%{"nameWithOwner" => "acme/app"}), 0}

        ["api", "--method", "GET", _path] ->
          {"{}", 0}

        ["pr", "list" | _rest] ->
          pull_request = Map.put(gh_pull_request("OPEN"), "headRefOid", nil)
          {Jason.encode!([pull_request]), 0}
      end
    end

    assert {:error, {:github_cli_unusable, {:github_pull_request_head_oid_missing, nil}}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: runner
             )
  end

  test "recovers an ambiguous gh create error by re-reading the exact open pull request" do
    {:ok, lookups} = Agent.start_link(fn -> 0 end)

    runner = fn _executable, args, _timeout_ms ->
      case args do
        ["auth", "status"] ->
          {:ok, "authenticated"}

        ["repo", "view", "acme/app", "--json", "nameWithOwner"] ->
          {:ok, Jason.encode!(%{"nameWithOwner" => "acme/app"})}

        ["api", "--method", "GET", _path] ->
          {:ok, "{}"}

        ["pr", "list" | _rest] ->
          count = Agent.get_and_update(lookups, &{&1, &1 + 1})

          pull_requests =
            if count == 0 do
              []
            else
              [gh_pull_request_without_name_with_owner("OPEN")]
            end

          {:ok, Jason.encode!(pull_requests)}

        ["pr", "create" | _rest] ->
          {:error, :already_exists}
      end
    end

    assert {:ok, %{url: "https://github.com/acme/app/pull/12", source: :gh}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: runner
             )

    assert Agent.get(lookups, & &1) == 2
  end

  test "surfaces unusable gh responses when no REST credential is available" do
    auth_failure = fn _executable, ["auth", "status"], _timeout_ms -> {"login required", 1} end

    assert {:error, {:github_auth_unavailable, :gh, {:github_command_failed, ["auth", "status"], 1, "login required"}}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: auth_failure
             )

    invalid_repo = fn _executable, args, _timeout_ms ->
      case args do
        ["auth", "status"] -> {"authenticated", 0}
        ["repo", "view" | _rest] -> {"not-json", 0}
      end
    end

    assert {:error, {:github_cli_unusable, {:github_cli_invalid_json, _message}}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: invalid_repo
             )

    invalid_pull_requests = fn _executable, args, _timeout_ms ->
      case args do
        ["auth", "status"] -> {"authenticated", 0}
        ["repo", "view" | _rest] -> {Jason.encode!(%{"nameWithOwner" => "acme/app"}), 0}
        ["api", "--method", "GET", _path] -> {"{}", 0}
        ["pr", "list" | _rest] -> {"{}", 0}
      end
    end

    assert {:error, {:github_cli_unusable, {:github_cli_invalid_pull_request_response, "%{}"}}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: "/opt/bin/gh",
               token: nil,
               command_runner: invalid_pull_requests
             )
  end

  test "REST reports repository, branch, and merged-PR conflicts without creating" do
    mismatch = fn :get, url, _headers, _body, _timeout ->
      assert String.ends_with?(url, "/repos/acme/app")
      {:ok, %{status: 200, body: %{"full_name" => "other/app"}}}
    end

    assert {:error, {:github_repository_mismatch, "acme/app", "other/app"}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: nil,
               token: "token",
               http_request: mismatch
             )

    missing_branch = fn method, url, _headers, _body, _timeout ->
      cond do
        method == :get and String.ends_with?(url, "/repos/acme/app") ->
          {:ok, %{status: 200, body: %{"full_name" => "acme/app"}}}

        method == :get and String.contains?(url, "/branches/") ->
          {:ok, %{status: 404, body: %{"message" => "Not Found"}}}
      end
    end

    assert {:error, {:remote_branch_not_found, "feature/sym-1"}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: nil,
               token: "token",
               http_request: missing_branch
             )

    merged_conflict = fn method, url, _headers, _body, _timeout ->
      cond do
        method == :get and String.ends_with?(url, "/repos/acme/app") ->
          {:ok, %{status: 200, body: %{"full_name" => "acme/app"}}}

        method == :get and String.contains?(url, "/branches/") ->
          {:ok, %{status: 200, body: %{}}}

        method == :get and String.contains?(url, "/pulls?") ->
          {:ok, %{status: 200, body: [%{rest_pull_request() | "state" => "closed", "merged_at" => "2026-08-27T00:00:00Z"}]}}

        method == :post ->
          # docs/negative-assertion-audit.md control-flow contract: fail explicitly if this branch is reached.
          flunk("merged branch PR must not create a duplicate")
      end
    end

    assert {:error, {:pull_request_conflict, "merged", "https://github.com/acme/app/pull/12"}} =
             PullRequest.ensure_open(issue(), project(),
               gh_executable: nil,
               token: "token",
               http_request: merged_conflict
             )
  end

  defp issue do
    %Issue{
      id: "issue-1",
      identifier: "SYM-1",
      title: "Ship PR handoff",
      state: "In Progress",
      branch_name: "feature/sym-1"
    }
  end

  defp project do
    %Schema.Project{
      repository_url: "git@github.com:acme/app.git",
      default_branch: "main"
    }
  end

  defp gh_pull_request(state) do
    %{
      "state" => state,
      "url" => "https://github.com/acme/app/pull/12",
      "headRefName" => "feature/sym-1",
      "headRefOid" => String.duplicate("a", 40),
      "baseRefName" => "main",
      "headRepository" => %{"nameWithOwner" => "acme/app"},
      "headRepositoryOwner" => %{"login" => "acme"}
    }
  end

  defp gh_pull_request_without_name_with_owner(state) do
    gh_pull_request(state)
    |> Map.put("headRepository", %{})
  end

  defp rest_pull_request do
    %{
      "number" => 12,
      "state" => "open",
      "html_url" => "https://github.com/acme/app/pull/12",
      "head" => %{"ref" => "feature/sym-1", "sha" => String.duplicate("a", 40), "repo" => %{"full_name" => "acme/app"}},
      "base" => %{"ref" => "main", "repo" => %{"full_name" => "acme/app"}},
      "merged_at" => nil
    }
  end

  defp option(args, option_name) do
    args
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.find_value(fn
      [^option_name, value] -> value
      _pair -> nil
    end)
  end
end
