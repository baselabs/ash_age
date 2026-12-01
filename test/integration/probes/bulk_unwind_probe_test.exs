# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.Probes.BulkUnwindProbeTest do
  @moduledoc """
  Verifies that AGE can create vertices from a list of maps passed to UNWIND.
  """
  use AshAge.DataCase, async: false
  @moduletag :integration
  @moduletag :probe

  test "AGE accepts UNWIND $rows AS row CREATE (n:Item) SET n.name = row.name" do
    with_graph(
      "itest_probe_p1",
      fn ->
        cypher = "UNWIND $rows AS row CREATE (n:Item) SET n.name = row.name RETURN n"
        params = %{"rows" => [%{"name" => "a"}, %{"name" => "b"}]}

        assert {:ok, %{num_rows: 2}} = cypher_query("itest_probe_p1", cypher, params)
      end,
      vlabels: ["Item"]
    )
  end
end
