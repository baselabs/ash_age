# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.Probes.InFilterParamProbeTest do
  @moduledoc """
  Verifies that AGE can use a bound list in an IN predicate. The list selects
  its members, and an empty list selects no nodes.
  """
  use AshAge.DataCase, async: false
  @moduletag :integration
  @moduletag :probe

  alias AshAge.Cypher.Parameterized
  alias AshAge.Type.Agtype
  alias Ecto.Adapters.SQL

  @cypher "MATCH (n:Node) WHERE n.id IN $ids RETURN n.id AS rid"
  @return_types [{:rid, :agtype}]

  defp run_in(graph, ids) do
    {sql, pg_params} = Parameterized.build(graph, @cypher, %{"ids" => ids}, @return_types)
    SQL.query(TestRepo, sql, pg_params)
  end

  defp reached(rows) do
    rows |> Enum.map(fn [rid] -> Agtype.decode(rid) end) |> Enum.sort()
  end

  test "`n.id IN $ids` selects the listed members (excludes the unlisted)" do
    graph = "itest_probe_s5c_in"

    with_graph(
      graph,
      fn ->
        {:ok, _} =
          cypher_query(
            graph,
            "CREATE (a:Node {id: 'a'}), (b:Node {id: 'b'}), (c:Node {id: 'c'}) RETURN a"
          )

        result = run_in(graph, ["a", "c"])

        assert {:ok, %{rows: rows}} = result,
               "expected AGE to bind the list parameter, got: #{inspect(result)}"

        assert reached(rows) == ["a", "c"]
      end,
      vlabels: ["Node"]
    )
  end

  test "an empty list parameter selects no nodes" do
    graph = "itest_probe_s5c_in_empty"

    with_graph(
      graph,
      fn ->
        {:ok, _} =
          cypher_query(
            graph,
            "CREATE (a:Node {id: 'a'}), (b:Node {id: 'b'}), (c:Node {id: 'c'}) RETURN a"
          )

        result = run_in(graph, [])

        assert {:ok, %{rows: rows}} = result,
               "expected AGE to accept an empty-list `IN $ids` param and return nothing; " <>
                 "got #{inspect(result)}. If AGE errors specifically on an EMPTY-list IN param, " <>
                 "the In-filter fix must guard empty lists — record the exact error here."

        # PASS => an empty param matches nothing (the fix's empty-list boundary).
        assert reached(rows) == []
      end,
      vlabels: ["Node"]
    )
  end
end
