defmodule SymphonyElixir.Worker.PayloadTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Worker.Payload

  test "accepts the versioned opaque execution contract" do
    assert {:ok, payload} = Payload.parse(valid_payload())
    assert payload.repository == "https://example.test/repo.git"
    assert payload.source_strategy == "clone"
    assert payload.checkout_depth == 1
    assert payload.initialize_timeout_seconds == 60
    assert payload.codex.prompt == "Implement the task."

    assert payload.codex.issue == %{
             identifier: "SYM-45",
             title: "Align worker payloads",
             description: "Classify host push from structured evidence."
           }

    assert payload.codex.config["model"] == "gpt-6-luna"
    assert payload.codex.config["reasoning_effort"] == "xhigh"
    assert payload.codex.config["thread_sandbox"] == "danger-full-access"
    assert payload.codex.config["turn_sandbox_policy"] == %{"type" => "dangerFullAccess"}
    assert Enum.map(payload.gates, & &1.command) == ["scripts/check.sh"]
    assert Map.has_key?(Map.from_struct(payload), :workflow_version_id) == false
  end

  test "rejects missing gates and unsupported versions" do
    assert {:error, {:invalid_execution_payload, _}} = Payload.parse(Map.delete(valid_payload(), "required_gates"))
    assert {:error, {:invalid_execution_payload, _}} = Payload.parse(%{"version" => 2})
  end

  test "accepts an empty required gates list" do
    assert {:ok, payload} = Payload.parse(Map.put(valid_payload(), "required_gates", []))
    assert payload.gates == []
  end

  test "rejects incomplete or invalid source decisions without defaults" do
    for invalid <- [
          Map.delete(valid_payload(), "checkout_depth"),
          Map.put(valid_payload(), "checkout_depth", 0),
          Map.put(valid_payload(), "initialize_timeout_seconds", 0),
          Map.put(valid_payload(), "source_strategy", "worktree")
        ] do
      assert {:error, {:invalid_execution_payload, _message}} = Payload.parse(invalid)
    end
  end

  test "preserves validation of configured gates" do
    invalid = Map.put(valid_payload(), "required_gates", [%{"command" => "", "timeout_seconds" => 600}])

    assert {:error, {:invalid_execution_payload, _}} = Payload.parse(invalid)
  end

  test "validates codex model and reasoning effort in the config slice" do
    invalid =
      valid_payload()
      |> put_in(["codex", "model"], "gpt-6-luna")
      |> put_in(["codex", "reasoning_effort"], "ultra")

    assert {:error, {:invalid_execution_payload, message}} = Payload.parse(invalid)
    assert message =~ "codex config invalid:"
    assert message =~ "codex.reasoning_effort"
    assert message =~ "for model gpt-6-luna"
  end

  test "rejects credentials and workflow version fields anywhere in the payload" do
    assert {:error, {:invalid_execution_payload, "forbidden field token"}} =
             Payload.parse(Map.put(valid_payload(), "token", "secret"))

    assert {:error, {:invalid_execution_payload, "forbidden field workflow_version_id"}} =
             Payload.parse(Map.put(valid_payload(), "workflow_version_id", "old"))

    assert {:error, {:invalid_execution_payload, "repository credentials are forbidden"}} =
             valid_payload()
             |> Map.put("repository", "https://user:pass@example.test/repo.git")
             |> Payload.parse()
  end

  defp valid_payload do
    %{
      "backend" => "codex_agent",
      "version" => 1,
      "repository" => "https://example.test/repo.git",
      "default_branch" => "main",
      "branch" => "work",
      "source_strategy" => "clone",
      "checkout_depth" => 1,
      "initialize_timeout_seconds" => 60,
      "hooks" => [],
      "codex" => %{
        "command" => "codex app-server",
        "model" => "gpt-6-luna",
        "reasoning_effort" => "xhigh",
        "pre_start_commands" => [],
        "approval_policy" => "never",
        "thread_sandbox" => "danger-full-access",
        "turn_sandbox_policy" => %{"type" => "dangerFullAccess"},
        "turn_timeout_ms" => 60_000,
        "read_timeout_ms" => 5_000,
        "stall_timeout_ms" => 30_000,
        "prompt" => "Implement the task.",
        "profile" => "implementation",
        "issue" => %{
          "identifier" => "SYM-45",
          "title" => "Align worker payloads",
          "description" => "Classify host push from structured evidence."
        }
      },
      "required_gates" => [%{"command" => "scripts/check.sh", "timeout_seconds" => 600}],
      "handoff" => %{"command" => "handoff", "timeout_seconds" => 60}
    }
  end
end
