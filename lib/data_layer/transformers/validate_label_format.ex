# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.Transformers.ValidateLabelFormat do
  @moduledoc false
  # Internal DSL-compile transformer: validates the label is a valid AGE
  # identifier.

  use Spark.Dsl.Transformer

  alias AshAge.Migration
  alias Spark.Dsl.Extension
  alias Spark.Dsl.Transformer, as: Tx
  alias Spark.Error.DslError

  def after?(AshAge.DataLayer.Transformers.EnsureLabelled), do: true
  def after?(_), do: false

  def before?(_), do: false

  def transform(dsl_state) do
    label = Tx.get_option(dsl_state, [:age], :label)

    if is_nil(label) or Migration.identifier?(label) do
      {:ok, dsl_state}
    else
      {:error,
       DslError.exception(
         module: Tx.get_persisted(dsl_state, :module),
         path: [:age, :label],
         location: Extension.get_opt_anno(dsl_state, [:age], :label),
         message:
           "Invalid label #{inspect(label)}. " <>
             "Must start with a letter or underscore and contain only " <>
             "alphanumeric characters and underscores."
       )}
    end
  end
end
