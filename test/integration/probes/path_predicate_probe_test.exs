# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.Probes.PathPredicateProbeTest do
  @moduledoc """
  Verifies that the supported AGE parser rejects ALL over a variable-length path.
  Attribute multitenancy uses fixed-length branches that bind each intermediate node.
  """
  use AshAge.DataCase, async: false
  @moduletag :integration
  @moduletag :probe

  test "AGE rejects ALL(n IN nodes(p) WHERE ...) on a variable-length path" do
    with_graph(
      "itest_probe_s5b",
      fn ->
        {:ok, _} =
          cypher_query(
            "itest_probe_s5b",
            "CREATE (a:Node {id: 'a', t: 'X'}), (m:Node {id: 'm', t: 'Y'}), " <>
              "(c:Node {id: 'c', t: 'X'}), (a)-[:LINK]->(m), (m)-[:LINK]->(c) RETURN a"
          )

        cypher =
          "UNWIND $ids AS sid " <>
            "MATCH p = (a:Node)-[:LINK*1..3]->(b:Node) " <>
            "WHERE a.id = sid.id AND ALL(n IN nodes(p) WHERE n.t = $t) " <>
            "RETURN DISTINCT b.id AS bid"

        result = cypher_query("itest_probe_s5b", cypher, %{"ids" => [%{"id" => "a"}], "t" => "X"})

        assert match?({:error, %Postgrex.Error{postgres: %{code: :syntax_error}}}, result),
               "expected a syntax error for ALL(nodes(p)), got: #{inspect(result)}"
      end,
      vlabels: ["Node"],
      elabels: ["LINK"]
    )
  end
end
