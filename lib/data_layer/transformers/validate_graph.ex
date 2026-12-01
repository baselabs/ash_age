# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.Transformers.ValidateGraph do
  @moduledoc false
  # Internal DSL-compile transformer: validates the graph name is a valid AGE
  # identifier.

  use Spark.Dsl.Transformer

  alias AshAge.Migration
  alias Spark.Dsl.Extension
  alias Spark.Dsl.Transformer, as: Tx
  alias Spark.Error.DslError

  def before?(_), do: true

  def transform(dsl_state) do
    graph = Tx.get_option(dsl_state, [:age], :graph)

    if is_nil(graph) or Migration.identifier?(graph) do
      {:ok, dsl_state}
    else
      {:error,
       DslError.exception(
         module: Tx.get_persisted(dsl_state, :module),
         path: [:age, :graph],
         location: Extension.get_opt_anno(dsl_state, [:age], :graph),
         message:
           "Invalid graph name #{inspect(graph)}. " <>
             "Must start with a letter or underscore and contain only " <>
             "alphanumeric characters and underscores."
       )}
    end
  end
end
