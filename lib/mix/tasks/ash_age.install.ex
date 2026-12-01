# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.AshAge.Install do
    @shortdoc "Installs ash_age wiring (config + Postgrex types). `mix igniter.install ash_age`"

    @moduledoc """
    #{@shortdoc}

    Wires Apache AGE into an existing Ecto repo. A project with one repo
    uses it automatically. Pass `--repo MyApp.GraphStore` (or
    `-r MyApp.GraphStore`) to select from multiple repos.

    The installer registers the agtype extension in the repo's Postgrex
    types definition, adds AGE session setup after any existing connection
    hook, and defaults Ash's string-length basis to `:codepoints`.

    Create the graph with `mix ash_age.gen.migration` and `mix ecto.migrate`
    after installing.
    """

    use Igniter.Mix.Task

    alias Igniter.Code.Common
    alias Igniter.Code.Function
    alias Igniter.Code.Keyword, as: CodeKeyword
    alias Igniter.Code.List, as: CodeList
    alias Igniter.Code.Module, as: CodeModule
    alias Igniter.Project.Application, as: ProjectApplication
    alias Igniter.Project.Config, as: ProjectConfig
    alias Igniter.Project.Module, as: ProjectModule
    alias Sourceror.Patch
    alias Sourceror.Zipper

    @age_extension AshAge.Postgrex.AgtypeExtension
    @age_hook {AshAge.Session, :setup, []}

    @impl Igniter.Mix.Task
    def info(_argv, _source) do
      %Igniter.Mix.Task.Info{schema: [repo: :string], aliases: [r: :repo]}
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      app = ProjectApplication.app_name(igniter)
      config = ProjectApplication.config_path(igniter)
      {igniter, configs} = config_sources(igniter, config)

      {igniter, repos} =
        ProjectModule.find_all_matching_modules(igniter, fn _module, zipper ->
          match?({:ok, _}, CodeModule.move_to_use(zipper, [Ecto.Repo, AshPostgres.Repo]))
        end)

      repos = Enum.uniq(repos ++ configured_repos(configs, app))

      case select_repo(repos, igniter.args.options[:repo]) do
        {:ok, repo} ->
          wire_repo(igniter, configs, Path.basename(config), app, repo)

        {:error, issue} ->
          Igniter.add_issue(igniter, issue)
      end
    end

    @doc false
    def instructions, do: AshAge.InstallInstructions.render()

    defp config_sources(igniter, config) do
      dir = Path.dirname(config)
      igniter = Igniter.include_glob(igniter, Path.join(dir, "**/*.exs"))

      sources =
        igniter.rewrite
        |> Rewrite.sources()
        |> Enum.filter(fn source ->
          source.path == config or
            (Path.extname(source.path) == ".exs" and String.starts_with?(source.path, dir <> "/"))
        end)

      {igniter, sources}
    end

    defp configured_repos(configs, app) do
      configs
      |> config_calls(app, [2, 3])
      |> Enum.flat_map(&repos_from_config/1)
    end

    defp repos_from_config(call) do
      with {:ok, list} <- ecto_repos_value(call),
           true <- CodeList.list?(list) do
        list
        |> Common.maybe_move_to_single_child_block()
        |> Zipper.down()
        |> Stream.unfold(fn
          nil -> nil
          item -> {module_at(item), Zipper.right(item)}
        end)
        |> Enum.reject(&is_nil/1)
      else
        _ -> []
      end
    end

    defp ecto_repos_value(call) do
      cond do
        Function.function_call?(call, :config, 2) ->
          with {:ok, options} <- Function.move_to_nth_argument(call, 1) do
            CodeKeyword.get_key(options, :ecto_repos)
          end

        Function.argument_equals?(call, 1, :ecto_repos) ->
          Function.move_to_nth_argument(call, 2)

        true ->
          :error
      end
    end

    defp select_repo([repo], nil), do: {:ok, repo}
    defp select_repo([], nil), do: {:error, "No Ecto repo found for ash_age to configure."}

    defp select_repo(repos, nil) do
      {:error, "Multiple Ecto repos found: #{inspect(Enum.sort(repos))}. Select one with --repo."}
    end

    defp select_repo(repos, name) do
      case Enum.find(repos, &(name in [inspect(&1), Atom.to_string(&1)])) do
        nil -> {:error, "The --repo value does not name an Ecto repo in this project."}
        repo -> {:ok, repo}
      end
    end

    defp wire_repo(igniter, configs, config, app, repo) do
      repo_options =
        for call <- config_calls(configs, app, 3),
            Function.argument_equals?(call, 1, repo),
            {:ok, options} <- [Function.move_to_nth_argument(call, 2)],
            do: options

      case configured_types(repo_options) do
        {:ok, types} ->
          igniter
          |> wire_types(config, app, repo, types)
          |> wire_hooks(configs, config, app, repo)
          |> ProjectConfig.configure_new(
            config,
            :ash,
            [:default_string_length_count],
            :codepoints
          )
          |> Igniter.add_notice("""
          Next, start an Apache AGE server, then run:
              mix ash_age.gen.migration create_my_graph -r #{inspect(repo)}
              mix ecto.migrate -r #{inspect(repo)}
              mix ash_age.verify -r #{inspect(repo)}
          """)

        :error ->
          Igniter.add_issue(
            igniter,
            "Could not inspect #{inspect(repo)} config. Declare its options as a keyword list " <>
              "and its Postgrex types as a module before installing ash_age."
          )
      end
    end

    defp config_calls(configs, app, arity) do
      Enum.flat_map(configs, fn source ->
        source
        |> Rewrite.Source.get(:quoted)
        |> Zipper.zip()
        |> Common.find_all(fn zipper ->
          Function.function_call?(zipper, :config, arity) and
            Function.argument_equals?(zipper, 0, app)
        end)
      end)
    end

    defp module_at(zipper) do
      zipper
      |> Common.maybe_move_to_single_child_block()
      |> Common.expand_alias()
      |> Zipper.node()
      |> ProjectModule.to_module_name()
    end

    defp configured_types(repo_options) do
      Enum.reduce_while(repo_options, {:ok, []}, fn options, {:ok, types} ->
        with true <- CodeList.list?(options),
             {:ok, type} <- CodeKeyword.get_key(options, :types),
             module when not is_nil(module) <- module_at(type) do
          {:cont, {:ok, [module | types]}}
        else
          :error -> {:cont, {:ok, types}}
          _ -> {:halt, :error}
        end
      end)
    end

    defp wire_types(igniter, config, app, repo, types) do
      if ProjectConfig.configures_key?(igniter, config, app, [repo, :types]) do
        Enum.reduce(Enum.uniq(types), igniter, &register_age_extension(&2, &1, false))
      else
        default = ProjectModule.module_name(igniter, "PostgrexTypes")

        igniter
        |> register_age_extension(default, true)
        |> then(fn igniter ->
          types
          |> Enum.uniq()
          |> List.delete(default)
          |> Enum.reduce(igniter, &register_age_extension(&2, &1, false))
        end)
        |> ProjectConfig.configure_new(config, app, [repo, :types], default)
      end
    end

    defp register_age_extension(igniter, module, create?) do
      case Enum.filter(Rewrite.sources(igniter.rewrite), &defines_types?(&1, module)) do
        [] when create? -> create_types_module(igniter, module)
        [] -> missing_types_definition(igniter, module)
        sources -> Enum.reduce(sources, igniter, &update_types_file(&2, &1.path, module))
      end
    end

    defp defines_types?(%Rewrite.Source{filetype: %Rewrite.Source.Ex{}} = source, module) do
      zipper = source |> Rewrite.Source.get(:quoted) |> Zipper.zip()
      match?({:ok, _}, Common.move_to(zipper, &types_definition?(&1, module)))
    end

    defp defines_types?(_source, _module), do: false

    defp create_types_module(igniter, module) do
      path = ProjectModule.proper_location(igniter, module)

      if Igniter.exists?(igniter, path) do
        missing_types_definition(igniter, module)
      else
        Igniter.create_new_file(igniter, path, types_module_source(module))
      end
    end

    defp update_types_file(igniter, path, module) do
      # Formatting the whole call would also remove brackets from trailing keyword options.
      Igniter.update_file(igniter, path, fn source ->
        patches =
          source
          |> Rewrite.Source.get(:quoted)
          |> Zipper.zip()
          |> Common.find_all(&types_definition?(&1, module))
          |> Enum.flat_map(&extension_patches/1)

        Rewrite.Source.update(source, :content, &Sourceror.patch_string(&1, patches))
      end)
    end

    defp extension_patches(call) do
      with {:ok, extensions} <- Function.move_to_nth_argument(call, 1),
           false <- age_extension?(extensions) do
        [prepend_age_extension(extensions)]
      else
        _ -> []
      end
    end

    defp types_definition?(call, module) do
      Function.function_call?(call, {Postgrex.Types, :define}, [2, 3]) and
        Function.argument_equals?(call, 0, module)
    end

    defp missing_types_definition(igniter, module) do
      Igniter.add_issue(
        igniter,
        "Could not find Postgrex.Types.define for #{inspect(module)}. " <>
          "Register AshAge.Postgrex.AgtypeExtension in its types definition."
      )
    end

    defp prepend_age_extension(zipper) do
      cond do
        CodeList.list?(zipper) ->
          prepend_to_extension_list(zipper)

        Function.function_call?(zipper, :++, 2) ->
          {:ok, left} = Function.move_to_nth_argument(zipper, 0)
          prepend_age_extension(left)

        true ->
          range = Sourceror.get_range(Zipper.node(zipper))
          Patch.new(range, &"[#{inspect(@age_extension)}] ++ (#{&1})")
      end
    end

    defp prepend_to_extension_list(zipper) do
      %{start: list_start} = Sourceror.get_range(Zipper.node(zipper))
      extension = inspect(@age_extension)

      case zipper |> Common.maybe_move_to_single_child_block() |> Zipper.down() do
        nil ->
          after_open = Keyword.update!(list_start, :column, &(&1 + 1))
          Patch.new(%{start: after_open, end: after_open}, extension)

        item ->
          %{start: start} = Sourceror.get_range(Zipper.node(item), include_comments: true)

          separator =
            if start[:line] == list_start[:line],
              do: ", ",
              else: ",\n" <> String.duplicate(" ", start[:column] - 1)

          Patch.new(%{start: start, end: start}, extension <> separator)
      end
    end

    defp age_extension?(zipper) do
      cond do
        CodeList.list?(zipper) ->
          is_integer(CodeList.find_list_item_index(zipper, &age_extension_entry?/1))

        Function.function_call?(zipper, :++, 2) ->
          Enum.any?([0, 1], fn index ->
            {:ok, operand} = Function.move_to_nth_argument(zipper, index)
            age_extension?(operand)
          end)

        true ->
          false
      end
    end

    defp age_extension_entry?(entry) do
      entry = Common.maybe_move_to_single_child_block(entry)

      case Zipper.node(entry) do
        {_, _} -> Common.nodes_equal?(Zipper.down(entry), @age_extension)
        _ -> Common.nodes_equal?(entry, @age_extension)
      end
    end

    defp wire_hooks(igniter, configs, config, app, repo) do
      Enum.reduce(configs, igniter, fn source, igniter ->
        Igniter.update_elixir_file(igniter, source.path, fn zipper ->
          Zipper.traverse(zipper, &update_hook_override(&1, app, repo))
        end)
      end)
      |> ProjectConfig.configure(config, app, [repo, :after_connect], @age_hook,
        updater: &compose_hook/1
      )
    end

    defp update_hook_override(call, app, repo) do
      with true <- Function.function_call?(call, :config, 3),
           true <- Function.argument_equals?(call, 0, app),
           true <- Function.argument_equals?(call, 1, repo),
           {:ok, updated} <- Function.update_nth_argument(call, 2, &update_hook/1) do
        updated
      else
        _ -> call
      end
    end

    defp update_hook(options) do
      with {:ok, hook} <- CodeKeyword.get_key(options, :after_connect) do
        compose_hook(hook)
      end
    end

    defp compose_hook(zipper) do
      if age_hook?(zipper) do
        {:ok, zipper}
      else
        code =
          quote do
            {AshAge.Session, :setup, [unquote(Zipper.node(zipper))]}
          end

        {:ok, Common.replace_code(zipper, code)}
      end
    end

    defp age_hook?(zipper) do
      zipper = Common.maybe_move_to_single_child_block(zipper)

      case Zipper.node(zipper) do
        {:{}, _, [_, _, _]} ->
          module = Zipper.down(zipper)

          Common.nodes_equal?(module, AshAge.Session) and
            Common.nodes_equal?(Zipper.right(module), :setup)

        {:&, _, [{:/, _, [_, _]}]} ->
          capture = zipper |> Zipper.down() |> Zipper.down()

          Function.function_call?(capture, {AshAge.Session, :setup}, 0) and
            Common.nodes_equal?(Zipper.right(capture), 1)

        _ ->
          false
      end
    end

    defp types_module_source(module) do
      """
      Postgrex.Types.define(
        #{inspect(module)},
        [AshAge.Postgrex.AgtypeExtension] ++ Ecto.Adapters.Postgres.extensions(),
        []
      )
      """
    end
  end
else
  defmodule Mix.Tasks.AshAge.Install do
    @shortdoc "Prints setup instructions for ash_age"

    @moduledoc """
    Prints step-by-step setup instructions for integrating ash_age
    into your application.

        $ mix ash_age.install

    With [Igniter](https://hex.pm/packages/igniter) installed, this task
    instead WRITES the wiring for you (or run `mix igniter.install ash_age`).
    """

    use Mix.Task

    @impl Mix.Task
    def run(_args) do
      Mix.shell().info(instructions())
    end

    @doc false
    def instructions, do: AshAge.InstallInstructions.render()
  end
end
