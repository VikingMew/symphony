defmodule SymphonyElixir.WorkflowFormCodexModelTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.{WorkflowForm, WorkflowSettingsPackage}

  test "empty workflow form uses the Symphony product model defaults" do
    draft = WorkflowForm.empty()

    assert draft["codex_model"] == "gpt-6.3-astra"
    assert draft["codex_reasoning_effort"] == "medium"
    assert WorkflowForm.field_errors(draft) == %{}

    assert {:ok, config} = WorkflowForm.to_config(draft)
    assert get_in(config, ["codex", "model"]) == "gpt-6.3-astra"
    assert get_in(config, ["codex", "reasoning_effort"]) == "medium"
  end

  test "example workflow imports the Symphony product model defaults" do
    yaml = File.read!("docs/examples/workflow.yml")
    assert {:ok, "workflow.yml", draft} = WorkflowSettingsPackage.import_draft(yaml, WorkflowForm.empty())

    assert draft["codex_model"] == "gpt-6.3-astra"
    assert draft["codex_reasoning_effort"] == "medium"
  end

  test "round-trips codex model and reasoning effort through workflow raw content" do
    model_efforts = [
      {"gpt-6.3-astra", "persistent"},
      {"gpt-6.2-sol", "ultra"},
      {"gpt-6.2-astra", "ultra"},
      {"gpt-6.1-terra", "ultra"},
      {"gpt-6.1-sol", "ultra"},
      {"gpt-6-astra", "ultra"},
      {"gpt-6-sol", "ultra"},
      {"gpt-6-luna", "max"},
      {"gpt-5.6-luna", "max"}
    ]

    for {model, effort} <- model_efforts do
      draft =
        WorkflowForm.empty()
        |> Map.put("codex_model", model)
        |> Map.put("codex_reasoning_effort", effort)

      assert {:ok, config} = WorkflowForm.to_config(draft)
      assert get_in(config, ["codex", "model"]) == model
      assert get_in(config, ["codex", "reasoning_effort"]) == effort

      assert {:ok, raw} = WorkflowForm.to_raw(draft)
      assert raw =~ ~s(model: "#{model}")
      assert raw =~ ~s(reasoning_effort: "#{effort}")

      assert {:ok, round_tripped} = WorkflowForm.from_raw(raw)
      assert round_tripped["codex_model"] == model
      assert round_tripped["codex_reasoning_effort"] == effort
    end
  end

  test "blank selectors clear explicit values and resolve to product defaults" do
    draft =
      WorkflowForm.from_loaded(%{
        config: %{
          "codex" => %{
            "command" => "codex app-server",
            "model" => "gpt-6-luna",
            "reasoning_effort" => "xhigh"
          }
        },
        prompt: "Prompt"
      })
      |> Map.put("codex_model", "")
      |> Map.put("codex_reasoning_effort", " ")

    assert {:ok, config} = WorkflowForm.to_config(draft)
    assert Map.has_key?(config["codex"], "model") == false
    assert Map.has_key?(config["codex"], "reasoning_effort") == false

    assert {:ok, settings} = Schema.parse(config)
    assert settings.codex.model == "gpt-6.3-astra"
    assert settings.codex.reasoning_effort == "medium"
  end

  test "codex selector field errors reject unknown values and unsupported combinations" do
    retired =
      WorkflowForm.empty()
      |> Map.put("codex_model", "gpt-5.3-codex-spark")

    assert WorkflowForm.field_errors(retired)["codex_model"] =~ "Codex model must be one of:"
    assert {:error, retired_message} = WorkflowForm.to_config(retired)
    assert retired_message =~ "Codex model must be one of:"

    invalid_model =
      WorkflowForm.empty()
      |> Map.put("codex_model", "gpt-future")

    assert WorkflowForm.field_errors(invalid_model)["codex_model"] =~ "Codex model must be one of:"
    assert {:error, message} = WorkflowForm.to_config(invalid_model)
    assert message =~ "Codex model must be one of:"

    invalid_effort =
      WorkflowForm.empty()
      |> Map.put("codex_reasoning_effort", "warp")

    assert WorkflowForm.field_errors(invalid_effort)["codex_reasoning_effort"] =~ "Codex reasoning effort must be one of:"
    assert {:error, message} = WorkflowForm.to_config(invalid_effort)
    assert message =~ "Codex reasoning effort must be one of:"

    unsupported =
      WorkflowForm.empty()
      |> Map.put("codex_model", "gpt-5.6-luna")
      |> Map.put("codex_reasoning_effort", "ultra")

    assert WorkflowForm.field_errors(unsupported)["codex_reasoning_effort"] ==
             "Codex reasoning effort must be one of low, medium, high, xhigh, max for model gpt-5.6-luna"

    assert {:error, message} = WorkflowForm.to_config(unsupported)
    assert message == "Codex reasoning effort must be one of low, medium, high, xhigh, max for model gpt-5.6-luna"

    luna_unsupported =
      WorkflowForm.empty()
      |> Map.put("codex_model", "gpt-6-luna")
      |> Map.put("codex_reasoning_effort", "ultra")

    assert WorkflowForm.field_errors(luna_unsupported)["codex_reasoning_effort"] ==
             "Codex reasoning effort must be one of low, medium, high, xhigh, max for model gpt-6-luna"
  end
end
