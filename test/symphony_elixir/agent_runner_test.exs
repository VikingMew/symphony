defmodule SymphonyElixir.AgentRunnerTest do
  use SymphonyElixir.TestSupport.LocalitySections.AgentRunner1
  use SymphonyElixir.TestSupport.LocalitySections.AgentRunner2
  use SymphonyElixir.TestSupport.LocalitySections.AgentRunner3

  alias SymphonyElixir.{AgentRunner, ExecutionBackend}
  alias SymphonyElixir.Linear.Issue

  @tag :execution_backend
  @tag :tmp_dir
  test "normal and operator runs preserve backend blocks and close the session", %{tmp_dir: workspace} do
    issue = %Issue{id: "issue", identifier: "MT-1", title: "Refine", state: "Refining"}
    blocked = {:blocked, %{reason: :approval_required, detail: %{"id" => "request"}, references: %{}}}

    backend = %ExecutionBackend{
      start_session: fn ^workspace, _opts -> {:ok, self()} end,
      run_turn: fn _session, _prompt, _issue, _opts -> blocked end,
      stop_session: fn owner ->
        send(owner, :closed)
        :ok
      end
    }

    opts = [
      workspace_creator: fn _, _, _ -> {:ok, workspace} end,
      backend_resolver: fn "codex_agent" -> {:ok, backend} end
    ]

    assert AgentRunner.run(issue, nil, opts) == blocked
    assert_received :closed
    assert AgentRunner.run_operator(:nap, "operator", nil, opts) == {:error, blocked}
    assert_received :closed
  end
end
