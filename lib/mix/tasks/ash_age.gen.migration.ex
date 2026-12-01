# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshAge.Gen.Migration do
  @shortdoc "Generates an AGE migration"

  @moduledoc """
  Generates a timestamped Ecto migration with Apache AGE boilerplate.

      $ mix ash_age.gen.migration NAME

  The generated migration uses `up/down` (not `change`) because AGE
  `execute/1` calls are not reversible.

  ## Arguments

  - `NAME` — The migration name in snake_case (e.g., `create_my_graph`)

  ## Options

  - `-r`, `--repo` — The repo to generate the migration for
  - `--migrations-path` — Custom path for the migration file
  - `--resource` — An AshAge resource module (repeatable). Generate its label and identity indexes.
  - `--graph` — Graph for a context-multitenant resource (repeat for each existing tenant graph).

  ## Examples

      $ mix ash_age.gen.migration create_my_graph
      $ mix ash_age.gen.migration add_person_label -r MyApp.Repo
      $ mix ash_age.gen.migration enforce_identities --resource MyApp.Person
      $ mix ash_age.gen.migration enforce_tenant_identities --resource MyApp.Doc --graph docs_a --graph docs_b
  """

  use Mix.Task

  import Mix.Generator
  import Mix.Ecto

  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAge.DataLayer
  alias AshAge.DataLayer.Info
  alias AshAge.Identity
  alias AshAge.Migration

  @impl Mix.Task
  # The operator supplies one validated migration name to this local Mix task.
  # sobelow_skip ["DOS.ModuleConcat"]
  def run(args) do
    no_umbrella!("ash_age.gen.migration")

    {opts, parsed} =
      OptionParser.parse!(args,
        strict: [repo: :string, migrations_path: :string, resource: :keep, graph: :keep],
        aliases: [r: :repo]
      )

    [name] = validate_args!(parsed)
    validate_migration_name!(name)

    repos = parse_repo(args)
    repo = List.first(repos)
    ensure_repo(repo, args)

    path = opts[:migrations_path] || source_repo_priv(repo, "migrations")
    check_for_duplicate!(path, name)

    file =
      Path.join(path, "#{timestamp()}_#{name}.exs")

    mod = Module.concat([repo, Migrations, Macro.camelize(name)])
    create_file(file, migration_source(mod, targets(opts, repo)))

    if open?(file) do
      Mix.shell().info("""

      Once you have customized the migration, run:

          $ mix ecto.migrate
      """)
    end
  end

  @doc false
  def migration_source(mod, []), do: migration_template(mod: mod)

  def migration_source(mod, targets) do
    targets =
      Enum.map(targets, fn {resource, graph} ->
        graph = Migration.validate_identifier!(graph)
        label = resource |> Info.label() |> Migration.validate_identifier!()
        {graph, label, Identity.indexes(resource, graph)}
      end)

    identity_migration_template(mod: mod, targets: targets)
  end

  defp targets(opts, repo) do
    resources = Keyword.get_values(opts, :resource)
    graphs = opts |> Keyword.get_values(:graph) |> Enum.uniq()

    if resources == [] and graphs != [], do: Mix.raise("--graph requires --resource")

    resources
    |> Enum.uniq()
    |> Enum.flat_map(&resource_targets(&1, repo, graphs))
  end

  # Resource modules already exist in the compiled host application.
  defp resource_targets(name, repo, graphs) do
    resource = Module.safe_concat([name])

    unless Code.ensure_loaded?(resource) and ResourceInfo.resource?(resource) and
             ResourceInfo.data_layer(resource) == DataLayer and Info.repo(resource) == repo do
      Mix.raise("#{name} must be an AshAge resource using #{inspect(repo)}")
    end

    if ResourceInfo.multitenancy_strategy(resource) == :context do
      if graphs == [], do: Mix.raise("supply --graph for each tenant graph of #{name}")
      Enum.map(graphs, &{resource, &1})
    else
      if graphs != [], do: Mix.raise("--graph is only accepted for context-multitenant resources")
      [{resource, Info.graph(resource)}]
    end
  rescue
    ArgumentError ->
      Mix.raise("could not load the compiled resource #{name}")
  end

  @doc false
  def validate_migration_name!(name) do
    unless name =~ ~r/\A[a-z][a-z0-9_]*\z/ do
      Mix.raise(
        "migration name must be snake_case (lowercase letters, numbers, and underscores, " <>
          "starting with a letter). Got: #{inspect(name)}"
      )
    end
  end

  defp validate_args!([name]) when is_binary(name), do: [name]

  defp validate_args!(_) do
    Mix.raise("""
    expected exactly one argument: the migration name

        mix ash_age.gen.migration NAME

    Example:

        mix ash_age.gen.migration create_my_graph
    """)
  end

  defp check_for_duplicate!(path, name) do
    pattern = Path.join(path, "*_#{name}.exs")

    case Path.wildcard(pattern) do
      [] ->
        :ok

      [existing | _] ->
        Mix.raise(
          "migration #{inspect(name)} already exists at #{existing}. " <>
            "Choose a different name or delete the existing migration."
        )
    end
  end

  defp source_repo_priv(repo, path) do
    priv = Mix.EctoSQL.source_repo_priv(repo)
    Path.join(priv, path)
  end

  defp timestamp do
    {{y, m, d}, {hh, mm, ss}} = :calendar.universal_time()
    "#{y}#{pad(m)}#{pad(d)}#{pad(hh)}#{pad(mm)}#{pad(ss)}"
  end

  defp pad(i) when i < 10, do: "0#{i}"
  defp pad(i), do: "#{i}"

  embed_template(:migration, """
  defmodule <%= inspect @mod %> do
    use Ecto.Migration
    import AshAge.Migration

    def up do
      # Create the AGE graph
      # create_age_graph("my_graph")

      # Create vertex labels
      # create_vertex_label("my_graph", MyApp.MyVertex)

      # Create edge labels
      # create_edge_label("my_graph", "MY_EDGE")

      # Create indexes on vertex properties
      # create_vertex_index("my_graph", "MyVertex", "tenant_id")
    end

    def down do
      # Drop the graph and all its data
      # drop_age_graph("my_graph")
    end
  end
  """)

  embed_template(:identity_migration, """
  defmodule <%= inspect @mod %> do
    use Ecto.Migration
    import AshAge.Migration, only: [create_age_graph: 1, create_vertex_label: 2]

    def up do
  <%= for {graph, label, indexes} <- @targets do %>    create_age_graph(<%= inspect graph %>)
      create_vertex_label(<%= inspect graph %>, <%= inspect label %>)
  <%= for index <- indexes do %>    execute(<%= inspect(index.create, printable_limit: :infinity) %>)
  <% end %><% end %>  end

    def down do
  <%= for {_graph, _label, indexes} <- Enum.reverse(@targets), index <- Enum.reverse(indexes) do %>    execute(<%= inspect index.drop %>)
  <% end %>  end
  end
  """)
end
