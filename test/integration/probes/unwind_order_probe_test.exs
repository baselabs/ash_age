# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.Probes.UnwindOrderProbeTest do
  @moduledoc """
  Verifies that UNWIND, CREATE, and RETURN preserve input order. Bulk creates
  use this order to pair the returned vertices with their changesets.
  """
  use AshAge.DataCase, async: false
  @moduletag :integration
  @moduletag :probe

  alias AshAge.Type.Agtype

  test "UNWIND ... RETURN preserves input order" do
    with_graph(
      "itest_probe_p4a",
      fn ->
        rows = for i <- 1..20, do: %{"idx" => i}
        cypher = "UNWIND $rows AS row CREATE (n:Ord) SET n.idx = row.idx RETURN n"

        {:ok, %{rows: returned}} = cypher_query("itest_probe_p4a", cypher, %{"rows" => rows})

        # Agtype.decode/1 returns a %AshAge.Type.Vertex{} struct whose `.properties`
        # is the property map (verified: lib/type/agtype.ex:49 `properties: data["properties"]`).
        idxs =
          Enum.map(returned, fn [vtext] ->
            vtext |> Agtype.decode() |> Map.fetch!(:properties) |> Map.fetch!("idx")
          end)

        assert idxs == Enum.to_list(1..20),
               "UNWIND did not preserve input order: #{inspect(idxs)}. " <>
                 "bulk_create must fall back to per-record for after_action-bearing batches."
      end,
      vlabels: ["Ord"]
    )
  end
end
