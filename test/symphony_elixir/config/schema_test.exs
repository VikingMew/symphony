defmodule SymphonyElixir.Config.SchemaTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Config.Schema

  test "description limits use defaults and reject non-positive or non-integer values" do
    assert {:ok, settings} = Schema.parse(%{})
    assert settings.profiles["refinement"]["description_limits"]["characters"] == 12_000
    assert settings.profiles["refinement"]["description_limits"]["lines"] == 400

    for invalid <- [0, -1, "12"] do
      config = %{
        "profiles" => %{
          "refinement" => %{"description_limits" => %{"characters" => invalid}}
        }
      }

      assert {:error, {:invalid_workflow_config, message}} = Schema.parse(config)
      assert message =~ "profiles.refinement.description_limits.characters must be a positive integer"
    end
  end

  test "description label overrides require positive integer limits" do
    config = %{
      "profiles" => %{
        "refinement" => %{
          "description_limits" => %{
            "label_overrides" => %{"complex" => %{"lines" => 0}}
          }
        }
      }
    }

    assert {:error, {:invalid_workflow_config, message}} = Schema.parse(config)
    assert message =~ "profiles.refinement.description_limits.label_overrides.complex.lines"
  end

  test "default policy uses the trimmed PR-first workflow" do
    assert Map.has_key?(Schema.default_profiles(), "merge") == false

    assert Schema.default_profiles()["implementation"]["allowed_updates"]["target_states"] ==
             ["In Progress", "Ready to Merge"]

    assert Schema.default_workflow_policy()["states"] == %{
             "Todo" => %{"profile" => "refinement"},
             "Refining" => %{"profile" => "refinement"},
             "Ready" => %{"profile" => "implementation"},
             "In Progress" => %{"profile" => "implementation"}
           }

    assert Schema.default_workflow_policy()["human_review_states"] == [
             "Needs Refinement Review",
             "Ready to Merge",
             "Blocked"
           ]

    assert length(Schema.default_workflow_policy()["allowed_transitions"]) == 16
  end

  test "persisted workflow policy cannot alter runtime routing" do
    persisted = %{
      "tracker" => %{
        "active_states" => ["Ready"],
        "terminal_states" => ["Canceled", "Cancelled", "Duplicate", "Done"]
      },
      "workflow" => %{
        "states" => %{"Legacy" => %{"profile" => "legacy"}},
        "human_review_states" => ["Legacy Review"],
        "allowed_transitions" => [%{"from" => "Legacy", "to" => "Legacy Review", "actor" => "robot"}]
      }
    }

    assert {:ok, settings} = Schema.parse(persisted)
    assert settings.workflow == Schema.default_workflow_policy()
    assert Schema.workflow_profile_for_state(settings, "Ready") == "implementation"
    assert Schema.workflow_profile_for_state(settings, "Legacy") == nil
    assert Schema.human_review_state?(settings, "Blocked")
    assert Schema.human_review_state?(settings, "Legacy Review") == false
  end

  test "validates and preserves analytics warning thresholds" do
    analytics = %{
      "refinement_rounds_average_max" => 2.0,
      "first_handoff_observed_return_rate_max" => 0.5,
      "blocked_rate_max" => 0.25,
      "latest_description_length_min" => 200,
      "rework_rate_max" => 0.4,
      "per_issue_total_tokens_max" => 100_000
    }

    assert {:ok, settings} = Schema.parse(%{"analytics" => analytics})
    assert Schema.to_external_config(settings)["analytics"] == analytics

    assert {:error, {:invalid_workflow_config, message}} =
             Schema.parse(%{"analytics" => Map.put(analytics, "blocked_rate_max", 1.1)})

    assert message =~ "blocked_rate_max"
  end

  test "codex model and reasoning effort use catalog-backed product defaults" do
    assert {:ok, settings} = Schema.parse(%{})
    assert settings.codex.model == "gpt-6.2-astra"
    assert settings.codex.reasoning_effort == "medium"

    external = Schema.to_external_config(settings)
    assert external["codex"]["model"] == "gpt-6.2-astra"
    assert external["codex"]["reasoning_effort"] == "medium"

    assert {:ok, settings} =
             Schema.parse(%{
               "codex" => %{
                 "command" => "codex app-server",
                 "model" => " gpt-6-astra ",
                 "reasoning_effort" => " ultra "
               }
             })

    assert settings.codex.model == "gpt-6-astra"
    assert settings.codex.reasoning_effort == "ultra"
    assert Schema.to_external_config(settings)["codex"]["model"] == "gpt-6-astra"
    assert Schema.to_external_config(settings)["codex"]["reasoning_effort"] == "ultra"

    for {model, effort} <- [{"gpt-6-sol", "ultra"}, {"gpt-6-luna", "max"}] do
      assert {:ok, settings} =
               Schema.parse(%{
                 "codex" => %{
                   "command" => "codex app-server",
                   "model" => model,
                   "reasoning_effort" => effort
                 }
               })

      assert settings.codex.model == model
      assert settings.codex.reasoning_effort == effort
    end

    assert {:ok, settings} =
             Schema.parse(%{
               "codex" => %{
                 "command" => "codex app-server",
                 "model" => "",
                 "reasoning_effort" => " "
               }
             })

    assert settings.codex.model == "gpt-6.2-astra"
    assert settings.codex.reasoning_effort == "medium"
    external = Schema.to_external_config(settings)
    assert external["codex"]["model"] == "gpt-6.2-astra"
    assert external["codex"]["reasoning_effort"] == "medium"
  end

  test "codex model and reasoning effort validation rejects invalid catalog values" do
    assert {:error, {:invalid_workflow_config, retired_message}} =
             Schema.parse(%{
               "codex" => %{
                 "command" => "codex app-server",
                 "model" => "gpt-5.3-codex-spark"
               }
             })

    assert retired_message =~ "codex.model must be one of:"

    assert {:error, {:invalid_workflow_config, message}} =
             Schema.parse(%{"codex" => %{"command" => "codex app-server", "model" => "gpt-future"}})

    assert message =~ "codex.model must be one of:"
    assert message =~ "gpt-6-luna"

    assert {:error, {:invalid_workflow_config, message}} =
             Schema.parse(%{"codex" => %{"command" => "codex app-server", "reasoning_effort" => "warp"}})

    assert message =~ "codex.reasoning_effort must be one of:"
    assert message =~ "xhigh"

    assert {:error, {:invalid_workflow_config, message}} =
             Schema.parse(%{
               "codex" => %{
                 "command" => "codex app-server",
                 "model" => "gpt-6-luna",
                 "reasoning_effort" => "ultra"
               }
             })

    assert message =~ "codex.reasoning_effort must be one of low, medium, high, xhigh, max for model gpt-6-luna"

    assert {:error, {:invalid_workflow_config, message}} =
             Schema.parse(%{
               "codex" => %{
                 "command" => "codex app-server",
                 "model" => "gpt-6-luna",
                 "reasoning_effort" => "ultra"
               }
             })

    assert message =~ "codex.reasoning_effort must be one of low, medium, high, xhigh, max for model gpt-6-luna"
  end

  test "codex command rejects model and reasoning effort overrides" do
    model_message =
      "codex.command must not set model; use the Settings / Runtime Codex model selector"

    for command <- [
          "codex -c model=gpt-6-luna app-server",
          "codex --config 'model=\"gpt-6-luna\"' app-server",
          "codex -cmodel=gpt-6-luna app-server",
          "codex -c=model=gpt-6-luna app-server",
          "codex --config=model=gpt-6-luna app-server",
          "codex -m gpt-6-luna app-server",
          "codex -m=gpt-6-luna app-server",
          "codex --model=gpt-6-luna app-server"
        ] do
      assert Schema.parse(%{"codex" => %{"command" => command}}) ==
               {:error, {:invalid_workflow_config, model_message}}
    end

    effort_message =
      "codex.command must not set model_reasoning_effort; use the Settings / Runtime reasoning effort selector"

    for command <- [
          "codex -c model_reasoning_effort=xhigh app-server",
          "codex --config 'model_reasoning_effort=\"xhigh\"' app-server"
        ] do
      assert Schema.parse(%{"codex" => %{"command" => command}}) ==
               {:error, {:invalid_workflow_config, effort_message}}
    end
  end

  test "codex command permits unrelated options and config keys" do
    for command <- [
          "codex app-server",
          "codex --config network_access=true app-server",
          "codex -c sandbox_workspace_write.writable_roots='[\"/tmp\"]' app-server",
          "codex --quiet app-server"
        ] do
      assert {:ok, settings} = Schema.parse(%{"codex" => %{"command" => command}})
      assert settings.codex.command == command
    end
  end
end
