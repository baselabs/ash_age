# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.Probes.EdgeLabelProvisionProbeTest do
  @moduledoc """
  Verifies that creating an edge also creates its label when only the vertex
  labels have been provisioned.
  """
  use AshAge.DataCase, async: false
  @moduletag :integration
  @moduletag :probe

  test "CREATE automatically provisions a missing edge label" do
    with_graph(
      "itest_probe_p4",
      fn ->
        {:ok, _} =
          cypher_query(
            "itest_probe_p4",
            "CREATE (a:Node) SET a.name = $a CREATE (b:Node) SET b.name = $b RETURN a",
            %{"a" => "s", "b" => "d"}
          )

        result =
          cypher_query(
            "itest_probe_p4",
            "MATCH (a:Node), (b:Node) WHERE a.name = $a AND b.name = $b CREATE (a)-[e:Unprovisioned]->(b) RETURN e",
            %{"a" => "s", "b" => "d"}
          )

        assert match?({:ok, %{num_rows: 1}}, result),
               "expected AGE to create the missing edge label, got: #{inspect(result)}"
      end,
      vlabels: ["Node"]
    )
  end
end
