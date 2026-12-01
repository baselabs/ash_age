# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.Transformers.PersistAttributes do
  @moduledoc false

  use Spark.Dsl.Transformer

  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAge.Migration
  alias Spark.Dsl.Transformer
  alias Spark.Error.DslError

  def after?(_), do: true

  def transform(dsl) do
    attributes = ResourceInfo.attributes(dsl)
    skip = Transformer.get_option(dsl, [:age], :skip, [])

    properties =
      attributes
      |> Enum.reject(&(&1.name in skip))
      |> Map.new(&{&1.name, to_string(&1.source || &1.name)})

    if valid_properties?(properties) do
      {:ok, persist(dsl, attributes, properties)}
    else
      {:error,
       DslError.exception(
         path: [:attributes],
         message: "Stored attributes must have unique, valid AGE property names"
       )}
    end
  end

  defp valid_properties?(properties) do
    names = Map.values(properties)
    Enum.all?(names, &Migration.identifier?/1) and names == Enum.uniq(names)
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
