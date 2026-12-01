# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.Transformers.PersistAttributes do
  @moduledoc false

  use Spark.Dsl.Transformer

  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAge.Migration
  alias Spark.Dsl.Entity
  alias Spark.Dsl.Transformer
  alias Spark.Error.DslError

  def after?(_), do: true

  def transform(dsl) do
    attributes = ResourceInfo.attributes(dsl)
    skip = Transformer.get_option(dsl, [:age], :skip, [])

    stored =
      attributes
      |> Enum.reject(&(&1.name in skip))
      |> Enum.map(&{&1, to_string(&1.source || &1.name)})

    counts = Enum.frequencies_by(stored, &elem(&1, 1))

    case Enum.find(stored, fn {_attr, name} ->
           not Migration.identifier?(name) or Map.fetch!(counts, name) > 1
         end) do
      nil ->
        properties = Map.new(stored, fn {attr, property} -> {attr.name, property} end)
        {:ok, persist(dsl, attributes, properties)}

      {attr, _property} ->
        {:error,
         DslError.exception(
           module: Transformer.get_persisted(dsl, :module),
           path: [:attributes, attr.name],
           location: Entity.anno(attr),
           message: "Stored attributes must have unique, valid AGE property names"
         )}
    end
  end

  defp persist(dsl, attributes, properties) do
    reverse = Map.new(properties, fn {name, property} -> {property, name} end)
    types = Map.new(attributes, &{&1.name, {&1.type, &1.constraints}})
    reservations = Map.new(reverse, fn {property, _name} -> {property, nil} end)

    dsl
    |> Transformer.persist(:age_attribute_map, properties)
    |> Transformer.persist(:age_property_map, reverse)
    |> Transformer.persist(:age_attribute_types, types)
    |> Transformer.persist(:age_parameter_reservations, reservations)
  end
end
