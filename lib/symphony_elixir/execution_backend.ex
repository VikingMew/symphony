defmodule SymphonyElixir.ExecutionBackend do
  @moduledoc """
  One execution session per agent run. Turns publish events through
  `:on_message`. Stopping a live session also cancels its current turn.
  """

  alias SymphonyElixir.Codex.AppServer

  @enforce_keys [:start_session, :run_turn, :stop_session]
  defstruct @enforce_keys

  @type backend_session :: {backend(), term()}
  @type turn_success :: %{required(:session_id) => String.t(), optional(:handoff) => term()}
  @type turn_result :: {:ok, turn_success()} | {:blocked, map()} | {:error, term()}

  @type backend :: %__MODULE__{
          start_session: (Path.t(), keyword() -> {:ok, term()} | {:error, term()}),
          run_turn: (term(), String.t(), map(), keyword() -> turn_result()),
          stop_session: (term() -> :ok)
        }

  @spec for_executor(String.t() | nil) :: {:ok, backend()} | {:error, {:unsupported_executor, term()}}
  def for_executor(type) when type in ["codex_agent", "backend_action"] do
    {:ok,
     %__MODULE__{
       start_session: &AppServer.start_session/2,
       run_turn: &AppServer.run_turn/4,
       stop_session: &AppServer.stop_session/1
     }}
  end

  def for_executor(type), do: {:error, {:unsupported_executor, type}}

  @spec open_session(backend(), Path.t(), keyword()) :: {:ok, backend_session()} | {:error, term()}
  def open_session(backend, workspace, opts) do
    with {:ok, handle} <- backend.start_session.(workspace, opts), do: {:ok, {backend, handle}}
  end

  @spec run_once(backend(), Path.t(), String.t(), map(), keyword(), (backend_session() -> term())) :: turn_result()
  def run_once(backend, workspace, prompt, issue, opts, session_observer) do
    with {:ok, session} <- open_session(backend, workspace, opts) do
      try do
        session_observer.(session)
        turn(session, prompt, issue, opts)
      after
        close_session(session)
      end
    end
  end

  @spec turn(backend_session(), String.t(), map(), keyword()) :: turn_result()
  def turn({backend, handle}, prompt, issue, opts), do: backend.run_turn.(handle, prompt, issue, opts)

  @spec close_session(backend_session()) :: :ok
  def close_session({backend, handle}), do: backend.stop_session.(handle)
end
