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

  - `-r`, `--repo` — The repo to generate the migration for (repeatable).
    Defaults to the application's configured Ecto repos.
  - `--migrations-path` — Custom path for the migration file
  - `--no-compile` — Skip compiling the application
  - `--no-deps-check` — Skip checking dependencies
  - `--resource` — An AshAge resource module (repeatable). Generate its label and identity indexes.
  - `--graph` — Graph for a context-multitenant resource (repeat for each existing tenant graph).

  Each selected repo needs its own migrations directory. Resource declarations
  are generated into the migration for the repo that the resource uses.

  Set `config :ecto_sql, migration_module: MyApp.CustomMigration` to use a
  custom migration module.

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

  @switches [
    repo: [:string, :keep],
    migrations_path: :string,
    no_compile: :boolean,
    no_deps_check: :boolean,
    resource: [:string, :keep],
    graph: [:string, :keep]
  ]

  @impl Mix.Task
  def run(args) do
    no_umbrella!("ash_age.gen.migration")

    {opts, parsed} =
      OptionParser.parse!(args, strict: @switches, aliases: [r: :repo])

    [name] = validate_args!(parsed)
    validate_migration_name!(name)

    repos = parse_repo(args)
    Enum.each(repos, &ensure_repo(&1, args))

    paths =
      Enum.map(repos, fn repo ->
        opts[:migrations_path] || Path.join(Mix.EctoSQL.source_repo_priv(repo), "migrations")
      end)

    if length(Enum.uniq_by(paths, &Path.expand/1)) != length(paths) do
      Mix.raise("each repo needs a separate migrations directory")
    end

    targets_by_repo = targets_by_repo(opts, repos)
    version = timestamp()

    repos
    |> Enum.zip(paths)
    |> Enum.map(fn {repo, path} ->
      check_for_duplicate!(path, name)
      file = Path.join(path, "#{version}_#{name}.exs")
      {file, source_for_repo(repo, name, Map.get(targets_by_repo, repo, []))}
    end)
    |> Enum.map(fn {file, source} -> write_migration(file, source) end)
  end

  # The operator supplies one validated migration name to this local Mix task.
  # sobelow_skip ["DOS.ModuleConcat"]
  defp source_for_repo(repo, name, targets) do
    mod = Module.concat([repo, Migrations, Macro.camelize(name)])
    migration_source(mod, targets)
  end

  defp write_migration(file, source) do
    create_file(file, source)

    if open?(file) do
      Mix.shell().info("""

      Once you have customized the migration, run:

          $ mix ecto.migrate
      """)
    end

    file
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

  defp targets_by_repo(opts, repos) do
    resources = Keyword.get_values(opts, :resource)
    graphs = opts |> Keyword.get_values(:graph) |> Enum.uniq()

    if resources == [] and graphs != [], do: Mix.raise("--graph requires --resource")

    resources
    |> Enum.uniq()
    |> Enum.map(&load_resource!(&1, repos))
    |> Enum.group_by(&Info.repo/1)
    |> Map.new(fn {repo, resources} ->
      {repo, Enum.flat_map(resources, &resource_targets(&1, graphs))}
    end)
  end

  # Resource modules already exist in the compiled host application.
  defp load_resource!(name, repos) do
    resource = Module.safe_concat([name])

    unless Code.ensure_loaded?(resource) and ResourceInfo.resource?(resource) and
             ResourceInfo.data_layer(resource) == DataLayer and Info.repo(resource) in repos do
      Mix.raise("#{name} must be an AshAge resource using one of #{inspect(repos)}")
    end

    resource
  rescue
    ArgumentError ->
      Mix.raise("could not load the compiled resource #{name}")
  end

  defp resource_targets(resource, graphs) do
    if ResourceInfo.multitenancy_strategy(resource) == :context do
      if graphs == [] do
        Mix.raise("supply --graph for each tenant graph of #{inspect(resource)}")
      end

      Enum.map(graphs, &{resource, &1})
    else
      if graphs != [], do: Mix.raise("--graph is only accepted for context-multitenant resources")
      [{resource, Info.graph(resource)}]
    end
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

  defp migration_module do
    case Application.get_env(:ecto_sql, :migration_module, Ecto.Migration) do
      module when is_atom(module) -> module
      other -> Mix.raise("Expected :migration_module to be a module, got: #{inspect(other)}")
    end
  end

  defp timestamp do
    {{y, m, d}, {hh, mm, ss}} = :calendar.universal_time()
    "#{y}#{pad(m)}#{pad(d)}#{pad(hh)}#{pad(mm)}#{pad(ss)}"
  end

  defp pad(i) when i < 10, do: "0#{i}"
  defp pad(i), do: "#{i}"

  embed_template(:migration, """
  defmodule <%= inspect @mod %> do
    use <%= inspect migration_module() %>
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
    use <%= inspect migration_module() %>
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
