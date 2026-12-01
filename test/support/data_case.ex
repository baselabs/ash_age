# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataCase do
  @moduledoc """
  Test case for live-AGE integration tests. Requires AGE_DATABASE_URL and a
  running Apache AGE database. Excluded from the default `mix test` run via the
  `:integration` tag unless AGE_DATABASE_URL is set (see test_helper.exs).

  AGE graph/label creation is DDL and is NOT rolled back by the Sandbox
  transaction, so `with_graph/3` creates each test's graph on a real (unboxed)
  connection and drops it afterward — isolation comes from the unique graph name
  plus `drop_graph`, not from transactional rollback.
  """
  use ExUnit.CaseTemplate

  import ExUnit.Assertions, only: [assert_receive: 2]

  alias AshAge.Cypher.Parameterized
  alias AshAge.Migration
  alias AshAge.Migration.ProvisionOptions
  alias Ecto.Adapters.SQL

  using do
    quote do
      alias AshAge.TestRepo
      import AshAge.DataCase
    end
  end

  @doc "Captures SQL statement text from the current test and its child processes."
  def capture_sql(fun) when is_function(fun, 0) do
    Code.ensure_loaded!(SQL)
    parent = self()
    tracer = spawn(fn -> collect_sql(parent, [], nil) end)
    session = :trace.session_create(:ash_age_test_sql, tracer, [])

    try do
      # The arity flag omits call arguments. The match spec adds only SQL text.
      match_spec = [{[:_, :"$1", :_, :_], [], [{:message, :"$1"}]}]
      1 = :trace.function(session, {SQL, :query, 4}, match_spec, [:global])
      1 = :trace.process(session, self(), true, [:call, :arity, :set_on_spawn])

      fun.()

      send(tracer, {:flush, session})
      assert_receive {^tracer, statements}, 1_000
      statements
    after
      :trace.session_destroy(session)
      Process.exit(tracer, :kill)
    end
  end

  defp collect_sql(parent, statements, delivered) do
    receive do
      {:trace, _pid, :call, {SQL, :query, 4}, sql} ->
        collect_sql(parent, [IO.iodata_to_binary(sql) | statements], delivered)

      {:flush, session} ->
        collect_sql(parent, statements, :trace.delivered(session, :all))

      {:trace_delivered, :all, ^delivered} ->
        send(parent, {self(), Enum.reverse(statements)})
    end
  end

  setup tags do
    pid = SQL.Sandbox.start_owner!(AshAge.TestRepo, shared: not tags[:async])
    on_exit(fn -> SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  @doc """
  Runs `fun` with a freshly created AGE graph and the given labels and resources,
  dropping the graph afterward. Graph DDL and the work inside `fun` run on a real
  (unboxed) connection because `create_graph` is not cleanly rolled back; the
  `drop_graph` in the `after` is what cleans up.

  The graph name and every label are passed through `AshAge.Migration.validate_identifier!/1`
  before interpolation — the same identifier discipline the library enforces in
  production, so this reusable helper never models an unchecked-interpolation pattern.
  """
  def with_graph(graph, fun, opts \\ []) when is_function(fun, 0) do
    options = ProvisionOptions.validate!(opts)
    graph = Migration.validate_identifier!(graph)
    vlabels = Enum.map(options.vlabels, &Migration.validate_identifier!/1)
    elabels = Enum.map(options.elabels, &Migration.validate_identifier!/1)
    resources = options.resources

    SQL.Sandbox.unboxed_run(AshAge.TestRepo, fn ->
      exec(~s|SELECT ag_catalog.create_graph('#{graph}')|)
      Enum.each(vlabels, &exec(~s|SELECT ag_catalog.create_vlabel('#{graph}', '#{&1}')|))
      Enum.each(elabels, &exec(~s|SELECT ag_catalog.create_elabel('#{graph}', '#{&1}')|))

      try do
        if resources != [],
          do: Migration.provision_tenant(AshAge.TestRepo, graph, resources: resources)

        fun.()
      after
        exec(~s|SELECT ag_catalog.drop_graph('#{graph}', true)|)
      end
    end)
  end

  @doc """
  Runs a Cypher query through the library's own parameterized builder and returns
  the raw `Ecto.Adapters.SQL.query/3` result — the seam every probe uses.
  """
  def cypher_query(graph, cypher, params \\ %{}) do
    {sql, pg_params} =
      if map_size(params) > 0 do
        Parameterized.build(graph, cypher, params)
      else
        Parameterized.build_static(graph, cypher)
      end

    SQL.query(AshAge.TestRepo, sql, pg_params)
  end

  @doc "Runs a raw SQL statement on the test Repo, returning the Postgrex result."
  def exec(sql, params \\ []) do
    SQL.query!(AshAge.TestRepo, sql, params)
  end
end
