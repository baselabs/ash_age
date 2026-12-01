# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.Verifiers.ValidateEdge do
  @moduledoc """
  Verifies AGE identifiers and the shared storage required by edge declarations.

  Edge labels are interpolated directly into Cypher (`MATCH (n)-[r:LABEL]->()`).
  Edge property keys are interpolated the same way `set_clauses` handles vertex
  property keys (`SET e.<key> = $prop_<key>`, in `CreateEdge.property_set/1`), so
  both are validated here at declaration time.
  """
  use Spark.Dsl.Verifier

  alias AshAge.Changes.EdgeCypher
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl_state) do
    module = Verifier.get_persisted(dsl_state, :module)

    dsl_state
    |> Verifier.get_entities([:age])
    |> Enum.filter(&match?(%AshAge.Edge{}, &1))
    |> Enum.reduce_while(:ok, fn edge, :ok ->
      case edge_error(dsl_state, module, edge) do
        nil ->
          {:cont, :ok}

        message ->
          {:halt,
           {:error,
            DslError.exception(
              module: module,
              path: [:age, :edge, edge.name],
              message: message
            )}}
      end
    end)
  end

  defp edge_error(dsl_state, module, edge) do
    invalid = Enum.find([edge.label | edge.properties], &(not valid_identifier?(&1)))

    cond do
      invalid ->
        "edge #{inspect(edge.name)} has an invalid AGE identifier #{inspect(invalid)}. " <>
          "Must start with a letter or underscore and contain only alphanumeric " <>
          "characters and underscores."

      edge.destination != module and not EdgeCypher.shared_storage?(dsl_state, edge.destination) ->
        "edge endpoints must share one AGE repo and graph scope"

      true ->
        nil
    end
  end

  defp valid_identifier?(atom) when is_atom(atom) do
    AshAge.Migration.identifier?(atom)
  end
end
