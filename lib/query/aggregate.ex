# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Query.Aggregate do
  @moduledoc """
  Translates same-resource aggregates into Cypher projections and loads their results.
  """

  alias Ash.Error.Query.{AggregatesNotSupported, InvalidQuery}
  alias Ash.Resource.Attribute
  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAge.DataLayer.Info
  alias AshAge.Errors.{QueryFailed, UnsupportedFilter}
  alias AshAge.Migration
  alias AshAge.Type.{Agtype, Cast}
  alias Decimal.Error, as: DecimalError

  @doc false
  def expression(%{query: %{resource: resource}, relationship_path: []} = aggregate, resource) do
    projection(aggregate, resource)
  end

  def expression(_aggregate, resource) do
    {:error,
     AggregatesNotSupported.exception(
       resource: resource,
       feature: "aggregating another resource or a relationship path"
     )}
  end

  defp projection(%{kind: :exists}, _resource), do: {:ok, :exists}

  defp projection(aggregate, resource) do
    with {:ok, field} <- field(aggregate, resource),
         {:ok, property, numeric?} <- property(field, aggregate.kind, resource) do
      opts = [uniq?: aggregate.uniq?, numeric?: numeric?]
      {:ok, expr({aggregate.kind, property, opts})}
    end
  end

  defp field(%{kind: :count, field: nil, uniq?: true}, resource) do
    case ResourceInfo.primary_key(resource) do
      [field] ->
        {:ok, field}

      _ ->
        {:error,
         InvalidQuery.exception(
           message: "A distinct count without a field requires a single primary key"
         )}
    end
  end

  defp field(%{kind: :count, field: nil}, _resource), do: {:ok, nil}
  defp field(%{field: %Attribute{name: field}}, _resource), do: {:ok, field}
  defp field(%{field: field}, _resource) when not is_nil(field), do: {:ok, field}

  defp field(%{kind: kind}, resource) do
    case ResourceInfo.primary_key(resource) do
      [field | _] -> {:ok, field}
      [] -> {:error, UnsupportedFilter.exception(operator: kind)}
    end
  end

  defp property(nil, _kind, _resource), do: {:ok, nil, false}

  defp property(field, kind, resource) when is_atom(field) do
    with {:ok, property} <- Map.fetch(Info.attribute_map(resource), field),
         {:ok, {type, constraints}} <- Map.fetch(Info.attribute_types(resource), field) do
      aggregate_property(kind, field, property, Cast.storage_class(type, constraints))
    else
      :error -> {:error, UnsupportedFilter.exception(operator: kind, field: field)}
    end
  end

  defp property(_field, kind, _resource),
    do: {:error, UnsupportedFilter.exception(operator: kind)}

  defp aggregate_property(:count, _field, property, _storage), do: {:ok, property, false}

  defp aggregate_property(kind, field, _property, :binary),
    do: {:error, UnsupportedFilter.exception(operator: kind, field: field)}

  defp aggregate_property(_kind, _field, property, storage),
    do: {:ok, property, storage == :decimal}

  @doc false
  def expr({:count, nil, _opts}), do: "count(n)"

  def expr({:count, field, opts}) do
    distinct = if opts[:uniq?], do: "DISTINCT ", else: ""
    "count(#{distinct}#{property_ref(field)})"
  end

  def expr({kind, field, opts}) when kind in [:sum, :avg, :min, :max] do
    property = property_ref(field)
    operand = if opts[:numeric?], do: property <> "::numeric", else: property
    "#{kind}(#{operand})"
  end

  defp property_ref(field), do: "n.`#{Migration.validate_identifier!(field)}`"

  @doc false
  def decode(%{type: type, constraints: constraints, default_value: default}, raw) do
    case decode_scalar(raw) do
      nil -> cast_default(type, constraints, default)
      value -> {:ok, Cast.coerce_value(value, {type, constraints})}
    end
  rescue
    _error in [ArgumentError, DecimalError] ->
      invalid_value()
  end

  defp cast_default(_type, _constraints, nil), do: {:ok, nil}

  defp cast_default(type, constraints, default) do
    case Ash.Type.cast_input(type, default, constraints) do
      {:ok, value} -> {:ok, value}
      {:error, _} -> invalid_value()
    end
  end

  defp invalid_value, do: {:error, QueryFailed.exception(reason: :invalid_aggregate_value)}

  defp decode_scalar(raw) when is_binary(raw) do
    if String.ends_with?(raw, "::numeric") do
      raw |> String.replace_suffix("::numeric", "") |> Decimal.new()
    else
      Agtype.decode(raw)
    end
  end

  defp decode_scalar(raw), do: Agtype.decode(raw)
end
