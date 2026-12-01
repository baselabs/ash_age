# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.Probes.TraverseUnionScopeProbeTest do
  @moduledoc """
  Verifies that the fixed-length UNION used for attribute multitenancy applies
  the tenant predicate to every node in a path. The cases cover both an excluded
  off-tenant intermediate and a reachable path within one tenant.
  """
  use AshAge.DataCase, async: false
  @moduletag :integration
  @moduletag :probe

  alias AshAge.Cypher.Parameterized
  alias AshAge.Type.Agtype
  alias Ecto.Adapters.SQL

  # Fixed-length UNION expansion for min=1..max=2, per-node tenant scoping on $t,
  # source pinned by `UNWIND $ids AS sid ... WHERE a.id = sid.id`. Basic MATCH
  # only (no path variable, no nodes()/ALL()); intermediate `m1` is UNLABELED —
  # traversal may encounter unlabeled intermediate nodes. Both branches RETURN the same
  # aliases (s1, bid) as the UNION requires; UNWIND is repeated in each branch.
  @union_cypher "UNWIND $ids AS sid " <>
                  "MATCH (a:Node)-[:LINK]->(b:Node) " <>
                  "WHERE a.id = sid.id AND a.t = $t AND b.t = $t " <>
                  "RETURN DISTINCT a.id AS s1, b.id AS bid " <>
                  "UNION " <>
                  "UNWIND $ids AS sid " <>
                  "MATCH (a:Node)-[:LINK]->(m1)-[:LINK]->(b:Node) " <>
                  "WHERE a.id = sid.id AND a.t = $t AND m1.t = $t AND b.t = $t " <>
                  "RETURN DISTINCT a.id AS s1, b.id AS bid"

  @params %{"ids" => [%{"id" => "a"}], "t" => "X"}
  @return_types [{:s1, :agtype}, {:bid, :agtype}]

  defp run_union(graph) do
    {sql, pg_params} = Parameterized.build(graph, @union_cypher, @params, @return_types)
    SQL.query(TestRepo, sql, pg_params)
  end

  defp reached(rows) do
    rows |> Enum.map(fn [_s1, bid] -> Agtype.decode(bid) end) |> Enum.sort()
  end

  test "scoping every path node excludes an off-tenant intermediate" do
    graph = "itest_probe_s5bunion_x"

    with_graph(
      graph,
      fn ->
        # a(t=X) -> m(t=Y) -> c(t=X). Every path from a passes through the
        # off-tenant m. The UNION scoped to $t="X" must therefore reach NOTHING:
        #   length-1 a->m : excluded (m.t = Y != X)
        #   length-2 a->m->c : excluded (m.t = Y != X, on the m1 intermediate)
        {:ok, _} =
          cypher_query(
            graph,
            "CREATE (a:Node {id: 'a', t: 'X'}), (m:Node {id: 'm', t: 'Y'}), " <>
              "(c:Node {id: 'c', t: 'X'}), (a)-[:LINK]->(m), (m)-[:LINK]->(c) RETURN a"
          )

        result = run_union(graph)

        assert {:ok, %{rows: rows}} = result,
               "expected the UNION traversal query to run, got: #{inspect(result)}"

        # PASS => per-node scoping correctly EXCLUDES the off-tenant intermediate.
        assert reached(rows) == []
      end,
      vlabels: ["Node"],
      elabels: ["LINK"]
    )
  end

  test "UNION traversal returns paths whose nodes belong to the tenant" do
    graph = "itest_probe_s5bunion_reach"

    with_graph(
      graph,
      fn ->
        # a(t=X) -> b(t=X) -> c(t=X), all tenant X. Scoped to $t="X":
        #   length-1 reaches b
        #   length-2 reaches c (via b, b.t = X ok as the m1 intermediate)
        # Proves the mechanism is not vacuously empty; without this control an
        # empty Scenario 1 could be a false pass from silent breakage.
        {:ok, _} =
          cypher_query(
            graph,
            "CREATE (a:Node {id: 'a', t: 'X'}), (b:Node {id: 'b', t: 'X'}), " <>
              "(c:Node {id: 'c', t: 'X'}), (a)-[:LINK]->(b), (b)-[:LINK]->(c) RETURN a"
          )

        result = run_union(graph)

        assert {:ok, %{rows: rows}} = result,
               "expected the UNION traversal query to run, got: #{inspect(result)}"

        # PASS => the UNION genuinely traverses both lengths within the tenant.
        assert reached(rows) == ["b", "c"]
      end,
      vlabels: ["Node"],
      elabels: ["LINK"]
    )
  end
end
