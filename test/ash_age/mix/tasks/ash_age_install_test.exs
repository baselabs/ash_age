# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshAge.InstallTest do
  # Igniter evaluates the test project's config into the global application
  # environment while it runs, so these tests must not overlap other modules.
  use ExUnit.Case, async: false

  import Igniter.Test

  alias Mix.Tasks.AshAge.Install

  @graph_store """
  defmodule Test.GraphStore do
    use Ecto.Repo, otp_app: :test, adapter: Ecto.Adapters.Postgres
  end
  """

  @archive """
  defmodule Test.Archive do
    use Ecto.Repo, otp_app: :test, adapter: Ecto.Adapters.Postgres
  end
  """

  test "discovers an Ecto repo by its declaration and adds AGE defaults" do
    igniter =
      test_project(files: %{"lib/test/graph_store.ex" => @graph_store})
      |> Igniter.compose_task(Install)
      |> assert_creates("lib/test/postgrex_types.ex", fn contents ->
        assert contents =~ "Postgrex.Types.define("
        assert contents =~ "Test.PostgrexTypes"

        assert contents =~
                 "[AshAge.Postgrex.AgtypeExtension] ++ Ecto.Adapters.Postgres.extensions()"
      end)
      |> apply_igniter!()

    config = contents(igniter, "config/config.exs")
    assert config =~ "config :test, Test.GraphStore,"
    assert config =~ "after_connect: {AshAge.Session, :setup, []}"
    assert config =~ "types: Test.PostgrexTypes"
    assert config =~ "config :ash, default_string_length_count: :codepoints"

    igniter
    |> Igniter.compose_task(Install)
    |> assert_unchanged(["config/config.exs", "lib/test/postgrex_types.ex"])
    |> apply_igniter!()
  end

  test "composes a configured repo's hook and types and keeps its string-length basis" do
    config = """
    import Config

    config :test, ecto_repos: [Test.GraphStore]

    config :test, Test.GraphStore,
      after_connect: {Test.Hooks, :connect, [:graph]},
      types: Test.CustomTypes,
      pool_size: 7

    config :ash, default_string_length_count: :mixed
    """

    runtime = """
    import Config

    if config_env() == :prod do
      config :test, Test.GraphStore, after_connect: &Test.Hooks.connect/1
    end
    """

    types = """
    Postgrex.Types.define(
      Test.CustomTypes,
      [Test.CustomExtension],
      [decode_binary: :reference]
    )
    """

    igniter =
      test_project(
        files: %{
          "config/config.exs" => config,
          "config/runtime.exs" => runtime,
          "lib/test/custom_types.ex" => types
        }
      )
      |> Igniter.compose_task(Install)
      |> assert_has_patch("config/config.exs", """
      + | after_connect: {AshAge.Session, :setup, [{Test.Hooks, :connect, [:graph]}]},
      """)
      |> assert_has_patch("lib/test/custom_types.ex", """
      + | [AshAge.Postgrex.AgtypeExtension, Test.CustomExtension],
      """)
      |> refute_creates("lib/test/postgrex_types.ex")
      |> apply_igniter!()

    assert_content_equals(
      igniter,
      "config/config.exs",
      String.replace(
        config,
        "{Test.Hooks, :connect, [:graph]}",
        "{AshAge.Session, :setup, [{Test.Hooks, :connect, [:graph]}]}"
      )
    )

    assert contents(igniter, "config/runtime.exs") =~
             "after_connect: {AshAge.Session, :setup, [&Test.Hooks.connect/1]}"

    assert_content_equals(
      igniter,
      "lib/test/custom_types.ex",
      String.replace(
        types,
        "[Test.CustomExtension]",
        "[AshAge.Postgrex.AgtypeExtension, Test.CustomExtension]"
      )
    )

    igniter
    |> Igniter.compose_task(Install)
    |> assert_unchanged(["config/config.exs", "config/runtime.exs", "lib/test/custom_types.ex"])
    |> apply_igniter!()
  end

  test "prepends agtype to the existing list in a concatenated extensions argument" do
    config = """
    import Config

    config :test, ecto_repos: [Test.GraphStore]
    config :test, Test.GraphStore, types: Test.CustomTypes
    """

    types = """
    Postgrex.Types.define(
      Test.CustomTypes,
      [Test.CustomExtension] ++ Ecto.Adapters.Postgres.extensions()
    )
    """

    test_project(files: %{"config/config.exs" => config, "lib/test/custom_types.ex" => types})
    |> Igniter.compose_task(Install)
    |> apply_igniter!()
    |> assert_content_equals(
      "lib/test/custom_types.ex",
      String.replace(
        types,
        "[Test.CustomExtension]",
        "[AshAge.Postgrex.AgtypeExtension, Test.CustomExtension]"
      )
    )
  end

  test "uses --repo to wire one repo in a project with multiple repos" do
    config = """
    import Config

    config :test, Test.Archive, after_connect: {Test.Hooks, :connect, []}
    """

    igniter =
      test_project(
        files: %{
          "config/config.exs" => config,
          "lib/test/graph_store.ex" => @graph_store,
          "lib/test/archive.ex" => @archive
        }
      )
      |> Igniter.compose_task(Install, ["--repo", "Test.GraphStore"])
      |> apply_igniter!()

    config = contents(igniter, "config/config.exs")
    assert config =~ "config :test, Test.GraphStore,"
    assert config =~ "after_connect: {AshAge.Session, :setup, []}"
    assert config =~ "config :test, Test.Archive, after_connect: {Test.Hooks, :connect, []}"
  end

  test "reports an issue when multiple Ecto repos have no selection" do
    test_project(
      files: %{
        "lib/test/graph_store.ex" => @graph_store,
        "lib/test/archive.ex" => @archive
      }
    )
    |> Igniter.compose_task(Install)
    |> assert_has_issue(
      "Multiple Ecto repos found: [Test.Archive, Test.GraphStore]. Select one with --repo."
    )
    |> refute_creates("lib/test/postgrex_types.ex")
  end

  test "reports an issue when the explicit repo cannot be resolved" do
    test_project(files: %{"lib/test/graph_store.ex" => @graph_store})
    |> Igniter.compose_task(Install, ["-r", "Test.MissingRepo"])
    |> assert_has_issue("The --repo value does not name an Ecto repo in this project.")
    |> refute_creates("lib/test/postgrex_types.ex")
  end

  test "reports an issue when the project has no Ecto repo" do
    test_project(files: %{"lib/test/repo.ex" => "defmodule Test.Repo do\nend\n"})
    |> Igniter.compose_task(Install)
    |> assert_has_issue("No Ecto repo found for ash_age to configure.")
    |> refute_creates("lib/test/postgrex_types.ex")
  end

  defp contents(igniter, path) do
    igniter.rewrite
    |> Rewrite.source!(path)
    |> Rewrite.Source.get(:content)
  end

  describe "instructions/0" do
    test "includes Postgrex types step" do
      text = Install.instructions()
      assert text =~ "Postgrex Types"
      assert text =~ "Postgrex.Types.define"
      assert text =~ "AshAge.Postgrex.AgtypeExtension"
    end

    test "includes repo config step" do
      text = Install.instructions()
      assert text =~ "Configure Your Repo"
      assert text =~ "after_connect"
      assert text =~ "AshAge.Session"
      assert text =~ "types: MyApp.PostgrexTypes"
    end

    test "includes migration step" do
      text = Install.instructions()
      assert text =~ "Migration"
      assert text =~ "mix ash_age.gen.migration"
      assert text =~ "create_age_graph"
      assert text =~ "create_vertex_label"
    end

    test "includes resource definition step" do
      text = Install.instructions()
      assert text =~ "Ash Resource"
      assert text =~ "AshAge.DataLayer"
      assert text =~ "age do"
    end

    test "includes verify step" do
      text = Install.instructions()
      assert text =~ "Verify"
      assert text =~ "mix ash_age.verify"
    end
  end
end
