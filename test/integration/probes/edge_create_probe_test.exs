# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.Probes.EdgeCreateProbeTest do
  @moduledoc """
  Verifies that a parameterized MATCH and CREATE persists an edge that an
  independent query can traverse.
  """
  use AshAge.DataCase, async: false
  @moduletag :integration
  @moduletag :probe

  alias AshAge.Type.Agtype

  test "AGE accepts parameterized MATCH (a),(b) ... CREATE (a)-[:REL]->(b)" do
    with_graph(
      "itest_probe_p2",
      fn ->
        # Seed two vertices.
        assert {:ok, _} =
                 cypher_query(
                   "itest_probe_p2",
                   "CREATE (a:Node) SET a.name = $a CREATE (b:Node) SET b.name = $b RETURN a",
                   %{"a" => "src", "b" => "dst"}
                 )

        # Create the edge between them.
        create =
          cypher_query(
            "itest_probe_p2",
            "MATCH (a:Node), (b:Node) WHERE a.name = $a AND b.name = $b CREATE (a)-[e:REL]->(b) RETURN e",
            %{"a" => "src", "b" => "dst"}
          )

        assert {:ok, %{num_rows: 1}} = create

        # Independent read-back: the edge is persisted and traversable, proving the
        # CREATE landed a real relationship — not just that the statement returned a row.
        readback = cypher_query("itest_probe_p2", "MATCH (:Node)-[:REL]->(b:Node) RETURN b.name")
        assert {:ok, %{num_rows: 1, rows: [[dst]]}} = readback
        assert Agtype.decode(dst) == "dst"
      end,
      vlabels: ["Node"],
      elabels: ["REL"]
    )
  end
end
