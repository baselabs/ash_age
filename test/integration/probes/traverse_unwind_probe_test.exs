# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.Probes.TraverseUnwindProbeTest do
  @moduledoc """
  Verifies that AGE binds a list of maps via UNWIND and uses its fields to match
  sources in a variable-length traversal.
  """
  use AshAge.DataCase, async: false
  @moduletag :integration
  @moduletag :probe

  alias AshAge.Cypher.Parameterized
  alias AshAge.Type.Agtype
  alias Ecto.Adapters.SQL

  test "AGE combines UNWIND over map parameters with variable-length MATCH" do
    with_graph(
      "itest_probe_s5a",
      fn ->
        # Seed a 2-hop chain a -> b -> c, all :Node, edge :LINK.
        {:ok, _} =
          cypher_query(
            "itest_probe_s5a",
            "CREATE (a:Node {id: 'a'}), (b:Node {id: 'b'}), (c:Node {id: 'c'}), " <>
              "(a)-[:LINK]->(b), (b)-[:LINK]->(c) RETURN a"
          )

        cypher =
          "UNWIND $ids AS sid " <>
            "MATCH (a:Node)-[:LINK*1..2]->(b:Node) " <>
            "WHERE a.id = sid.id " <>
            "RETURN DISTINCT a.id AS s1, b.id AS bid"

        {sql, pg_params} =
          Parameterized.build("itest_probe_s5a", cypher, %{"ids" => [%{"id" => "a"}]}, [
            {:s1, :agtype},
            {:bid, :agtype}
          ])

        assert {:ok, %{rows: rows}} = SQL.query(TestRepo, sql, pg_params)

        reached = rows |> Enum.map(fn [_s1, bid] -> Agtype.decode(bid) end) |> Enum.sort()
        assert reached == ["b", "c"]
      end,
      vlabels: ["Node"],
      elabels: ["LINK"]
    )
  end
end
