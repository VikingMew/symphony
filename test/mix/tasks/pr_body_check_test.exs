defmodule Mix.Tasks.PrBody.CheckTest do
  use ExUnit.Case, async: false

  alias Mix.Tasks.PrBody.Check
  import ExUnit.CaptureIO

  @template """
  #### Summary

  - <!-- Describe a completed change. -->

  #### Test Plan

  - [ ] <!-- Record a validation command or check. -->

  Fixes SYM-XX
  """

  @valid_body Path.expand("../../fixtures/pull_request_body.md", __DIR__) |> File.read!()

  setup do
    Mix.Task.reenable("pr_body.check")
    :ok
  end

  test "prints help" do
    assert capture_io(fn -> Check.run(["--help"]) end) =~ "mix pr_body.check --file"
  end

  test "accepts the runtime fixture with optional context and an unchecked checkbox" do
    in_temp_repo(fn ->
      write_contract_and_entry!()
      File.write!("body.md", @valid_body)
      assert capture_io(fn -> Check.run(["--file", "body.md"]) end) =~ "PR body format OK"
    end)
  end

  test "rejects drift between the docs contract and GitHub entry" do
    in_temp_repo(fn ->
      write_contract_and_entry!()
      File.write!(".github/pull_request_template.md", "drift")
      File.write!("body.md", @valid_body)

      assert_raise Mix.Error, ~r/has drifted from the canonical template/, fn ->
        Check.run(["--file", "body.md"])
      end
    end)
  end

  test "rejects missing and out-of-order required headings" do
    assert_invalid(String.replace(@valid_body, "#### Summary", "#### Notes"), "Missing required heading: #### Summary")

    reversed = """
    #### Test Plan

    - [x] checked

    #### Summary

    - changed

    Fixes SYM-1
    """

    assert_invalid(reversed, "Required headings are out of order")
  end

  test "rejects empty sections, placeholders, and invalid list shapes" do
    assert_invalid(
      "#### Summary\n\n#### Test Plan\n\n- [ ] checked\n\nFixes SYM-1",
      "Section cannot be empty: #### Summary"
    )

    assert_invalid(
      String.replace(
        @valid_body,
        "- Aligned runtime pull request validation with the docs-owned contract.",
        "<!-- todo -->"
      ),
      "placeholder comments"
    )

    assert_invalid(
      String.replace(
        @valid_body,
        "- Aligned runtime pull request validation with the docs-owned contract.",
        "plain text"
      ),
      "bullet item: #### Summary"
    )

    assert_invalid(String.replace(@valid_body, "- [ ] `mix test`", "- ran tests"), "checkbox item: #### Test Plan")
    assert_invalid(String.replace(@valid_body, "- [ ] `mix test`", "- [ ] "), "checkbox item: #### Test Plan")
  end

  test "rejects missing, imprecise, duplicate, and misplaced Linear closing references" do
    assert_invalid(String.replace(@valid_body, "Fixes SYM-1", ""), "Missing exact Linear closing reference")

    assert_invalid(
      String.replace(@valid_body, "Fixes SYM-1", "Fixes #SYM-1"),
      "Missing exact Linear closing reference"
    )

    assert_invalid(@valid_body <> "\nFixes SYM-2\n", "exactly one Linear closing reference")
    assert_invalid(@valid_body <> "\ntrailing prose\n", "must be the final independent line")
  end

  test "requires the docs-owned contract" do
    in_temp_repo(fn ->
      File.write!("body.md", @valid_body)
      assert_raise Mix.Error, ~r/Unable to read PR body contract/, fn -> Check.run(["--file", "body.md"]) end
    end)
  end

  defp assert_invalid(body, expected) do
    in_temp_repo(fn ->
      write_contract_and_entry!()
      File.write!("body.md", body)

      output =
        capture_io(:stderr, fn ->
          assert_invalid_check_raises()
        end)

      assert output =~ expected
    end)
  end

  defp assert_invalid_check_raises do
    assert_raise Mix.Error, ~r/PR body format invalid/, fn -> Check.run(["--file", "body.md"]) end
  end

  defp write_contract_and_entry! do
    File.mkdir_p!("docs")
    File.mkdir_p!(".github")

    File.write!("docs/pull-request-body.md", """
    contract
    <!-- pr-body-template:start -->
    #{String.trim(@template)}
    <!-- pr-body-template:end -->
    """)

    File.write!(".github/pull_request_template.md", String.trim(@template))
  end

  defp in_temp_repo(fun) do
    root = Path.join(System.tmp_dir!(), "pr-body-check-#{System.unique_integer([:positive, :monotonic])}")
    File.mkdir_p!(root)
    original_cwd = File.cwd!()

    try do
      File.cd!(root)
      fun.()
    after
      File.cd!(original_cwd)
      File.rm_rf!(root)
    end
  end
end
