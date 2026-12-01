# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Type.Cast do
  @moduledoc """
  Cast functions for mapping AGE vertex data to Ash resource attributes.
  """

  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Invalid.InvalidStoredData
  alias Ash.Range
  alias Ash.Vector
  alias AshAge.Type.Vertex
  alias Ecto.UUID

  # Wire-format tag prefixing every ash_age-encoded binary value. Its purpose is
  # to make read-back deterministic: a stored string carries the tag iff ash_age
  # base64-encoded it, so decoding is never a guess. Legacy or externally-written
  # values (no tag) are returned verbatim — a value that merely *looks* like
  # base64 is never silently decoded. `$` is outside both base64 alphabets, so the
  # tag can never collide with the encoded body. Values reach Cypher only as the
  # `$1` JSON parameter, so the `$` in the tag never touches query syntax.
  @binary_tag "$age64$"

  @dump_error "could not dump graph property to its Ash storage type"

  @doc false
  # Keep arbitrary bytes in the existing tagged AGE string format.
  def encode_binary(value) when is_binary(value), do: @binary_tag <> Base.encode64(value)

  @doc false
  # Resolves `type` to its Ash STORAGE class (`:binary`, `:date`,
  # `:utc_datetime`, `:naive_datetime`, `:string`, ...), through builtin
  # aliases and `Ash.Type.NewType` wrappers, honoring `constraints` exactly
  # the way Ash itself keys sort capability (`Ash.Type.storage_type/2`). This
  # is the ONE type-resolution home — the encoder, the decode gate, the filter
  # cast, and the classification verifiers all key off it (directly or via
  # binary_storage?/2), so a type can never be handled by one path and missed
  # by another. `nil`/unknown types → nil.
  def storage_class(type, constraints \\ [])
  def storage_class(nil, _constraints), do: nil

  def storage_class(type, constraints) do
    resolved = Ash.Type.get_type(type)
    if Ash.Type.ash_type?(resolved), do: Ash.Type.storage_type(resolved, constraints), else: nil
  end

  @doc false
  # TRUE when `type` stores as raw bytes — the classification predicate the
  # verifiers, the range/sort gates, and the encoder share.
  def binary_storage?(type, constraints \\ []), do: storage_class(type, constraints) == :binary

  # A "type spec" is a bare type (atom / module / `{:array, inner}`) or a
  # `{type, constraints}` tuple. Constraints are ALWAYS a keyword list, and an
  # array type's second element is always a type — the `is_list` guard cannot
  # confuse the two shapes. `Info.attribute_types/1` emits the tuple form, so
  # attribute constraints reach every wire path (encoder, decode gate, filter
  # cast) — the same constraints the verifiers and range/sort gates check;
  # without this, a type whose storage class depends on constraints would
  # verify one way and store another.
  defp normalize_spec({type, constraints}) when is_list(constraints), do: {type, constraints}

  defp normalize_spec(type) do
    type = Ash.Type.get_type(type)

    if Ash.Type.ash_type?(type) do
      {type, default_constraints(type)}
    else
      {type, []}
    end
  end

  defp default_constraints(type) do
    case Ash.Type.init(type, []) do
      {:ok, constraints} -> constraints
      {:error, _} -> raise ArgumentError, "graph property type requires declared constraints"
    end
  end

  @doc false
  def serialize_value(value, spec) do
    {type, constraints} = normalize_spec(spec)

    case storage_class(type, constraints) do
      nil -> to_wire(value, nil, constraints)
      storage -> dump(type, value, constraints, storage)
    end
  end

  defp dump(type, value, constraints, storage) do
    case Ash.Type.dump_to_native(type, value, constraints) do
      {:ok, native} -> to_wire(native, storage, constraints)
      _ -> raise InvalidAttribute, message: @dump_error
    end
  rescue
    _ ->
      error = InvalidAttribute.exception(message: @dump_error)
      reraise error, Enum.map(__STACKTRACE__, &without_arguments/1)
  end

  defp to_wire(nil, _storage, _constraints), do: nil
  defp to_wire(value, :binary, _constraints), do: encode_binary(value)
  defp to_wire(value, :uuid, _constraints), do: UUID.load!(value)

  defp to_wire(%Date{} = value, storage, _constraints) when storage in [nil, :date],
    do: Date.to_iso8601(value)

  defp to_wire(%DateTime{} = value, storage, _constraints)
       when storage in [nil, :utc_datetime, :utc_datetime_usec],
       do: DateTime.to_iso8601(value)

  defp to_wire(%NaiveDateTime{} = value, storage, _constraints)
       when storage in [nil, :naive_datetime, :naive_datetime_usec],
       do: NaiveDateTime.to_iso8601(value)

  defp to_wire(%Time{} = value, storage, _constraints) when storage in [nil, :time, :time_usec],
    do: Time.to_iso8601(value)

  defp to_wire(%Decimal{} = value, :decimal, _constraints), do: Decimal.to_string(value)
  defp to_wire(%Vector{} = value, :vector, _constraints), do: Vector.to_list(value)
  defp to_wire(value, :duration, _constraints), do: Duration.to_iso8601(value)

  defp to_wire(%Range{} = value, :range, constraints) do
    value |> Map.from_struct() |> convert_bounds(constraints, &to_wire/3)
  end

  defp to_wire(values, {:array, item_storage}, constraints) do
    Enum.map(values, &to_wire(&1, item_storage, constraints[:items] || []))
  end

  defp to_wire(value, _storage, _constraints), do: value

  @doc """
  Converts a vertex to a map of resource attributes.

  - Extracts `vertex.properties`
  - Uses `vertex.id` as a fallback for an unsourced `:id` attribute
  - Applies `property_map` for any name remapping
  - Coerces types based on `attribute_types` (e.g., ISO8601 strings -> Date/DateTime)
  """
  @spec vertex_to_resource_attrs(Vertex.t(), map(), map()) :: map()
  def vertex_to_resource_attrs(%Vertex{} = vertex, property_map, attribute_types) do
    attrs =
      for {key, value} <- vertex.properties,
          {:ok, attr} <- [Map.fetch(property_map, to_string(key))],
          into: %{} do
        {attr, coerce_value(value, Map.get(attribute_types, attr))}
      end

    if vertex.id != nil and Map.get(property_map, "id") == :id do
      Map.put_new(attrs, :id, vertex.id)
    else
      attrs
    end
  end

  def vertex_to_resource_attrs(_other, _property_map, _attribute_types), do: %{}

  @doc "Loads a decoded AGE property through the declared Ash type."
  @spec coerce_value(term(), atom() | module() | tuple() | nil) :: term()
  def coerce_value(value, spec) do
    {type, constraints} = normalize_spec(spec)

    case storage_class(type, constraints) do
      nil -> value
      storage -> load(type, value, constraints, storage)
    end
  end

  defp load(type, value, constraints, storage) do
    native = from_wire(value, storage, constraints)

    case Ash.Type.cast_stored(type, native, constraints) do
      {:ok, casted} -> casted
      _ -> raise InvalidStoredData, field: "graph property"
    end
  rescue
    _ ->
      error = InvalidStoredData.exception(field: "graph property")
      reraise error, Enum.map(__STACKTRACE__, &without_arguments/1)
  end

  # Failure frames can carry the original callback arguments.
  defp without_arguments({module, function, args, location}) when is_list(args),
    do: {module, function, length(args), location}

  defp without_arguments(frame), do: frame

  defp from_wire(nil, _storage, _constraints), do: nil

  defp from_wire(@binary_tag <> encoded = original, :binary, _constraints) do
    case Base.decode64(encoded) do
      {:ok, decoded} -> decoded
      :error -> original
    end
  end

  defp from_wire(value, :uuid, _constraints), do: UUID.dump!(value)
  defp from_wire(value, :date, _constraints) when is_binary(value), do: Date.from_iso8601!(value)

  defp from_wire(value, storage, _constraints)
       when is_binary(value) and storage in [:utc_datetime, :utc_datetime_usec] do
    {:ok, datetime, _offset} = DateTime.from_iso8601(value)
    datetime
  end

  defp from_wire(value, storage, _constraints)
       when is_binary(value) and storage in [:naive_datetime, :naive_datetime_usec],
       do: NaiveDateTime.from_iso8601!(value)

  defp from_wire(value, storage, _constraints)
       when is_binary(value) and storage in [:time, :time_usec],
       do: Time.from_iso8601!(value)

  defp from_wire(value, :decimal, _constraints) when is_binary(value), do: Decimal.new(value)

  defp from_wire(value, :range, constraints) when is_map(value),
    do: convert_bounds(value, constraints, &from_wire/3)

  defp from_wire(values, {:array, item_storage}, constraints) do
    Enum.map(values, &from_wire(&1, item_storage, constraints[:items] || []))
  end

  defp from_wire(value, _storage, _constraints), do: value

  defp convert_bounds(value, constraints, convert) do
    inner = constraints[:inner_constraints] || []
    storage = storage_class(constraints[:inner_type], inner)

    Map.new(value, fn {key, bound} ->
      if key in [:lower, :upper, "lower", "upper"] do
        {key, convert.(bound, storage, inner)}
      else
        {key, bound}
      end
    end)
  end
end
