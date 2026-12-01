# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.Verifiers.ValidateTraversal do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAge.ManualRelationships.Traverse
  alias Spark.Dsl.Entity
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl) do
    module = Verifier.get_persisted(dsl, :module)
    errors = Enum.flat_map(ResourceInfo.relationships(dsl), &verify_relationship(module, &1))

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp verify_relationship(module, %{manual: {Traverse, opts}} = relationship) do
    case Traverse.validate_opts(opts) do
      {:ok, _} ->
        []

      {:error, error} ->
        [
          DslError.exception(
            module: module,
            path: [:relationships, relationship.name, :manual],
            location: Entity.anno(relationship),
            message: Exception.message(error)
          )
        ]
    end
  end

  defp verify_relationship(_module, _relationship), do: []
end
