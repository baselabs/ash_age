# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Type.Path do
  @moduledoc """
  Path type for AGE graph traversal results.
  """

  defstruct [:vertices, :edges]

  @type t :: %__MODULE__{
          vertices: list(AshAge.Type.Vertex.t()),
          edges: list(AshAge.Type.Edge.t())
        }
end
