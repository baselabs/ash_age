# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.Probes.MissingGraphProbeTest do
  @moduledoc """
  Verifies that AGE returns an error for a missing graph. Context-tenant reads
  rely on this behavior to report an unprovisioned tenant graph.
  """
  use AshAge.DataCase, async: false
  @moduletag :integration
  @moduletag :probe

  alias AshAge.DataCase

  test "querying a never-provisioned graph errors (fail-closed), not empty" do
    # A graph name we deliberately never create.
    result = DataCase.cypher_query("mt_missing_graph_probe", "MATCH (n:Ghost) RETURN n")

    assert match?({:error, _}, result),
           "expected AGE to report a missing graph, got: #{inspect(result)}"
  end
end
