# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.Transformers.ValidateGraph do
  @moduledoc false
  # Internal DSL-compile transformer: validates the graph name is a valid AGE
  # identifier.

  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer, as: Tx
  alias Spark.Error.DslError

  def before?(_), do: true

  def transform(dsl_state) do
    graph = Tx.get_option(dsl_state, [:age], :graph)

    if graph do
      graph_str = to_string(graph)

      if AshAge.Migration.identifier?(graph_str) do
        {:ok, dsl_state}
      else
        {:error,
         DslError.exception(
           path: [:age, :graph],
           message:
             "Invalid graph name #{inspect(graph)}. " <>
               "Must start with a letter or underscore and contain only alphanumeric characters and underscores."
         )}
      end
    else
      {:ok, dsl_state}
    end
  end
end
