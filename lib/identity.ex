# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Identity do
  @moduledoc false

  alias Ash.Resource.Attribute
  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAge.DataLayer.Info
  alias AshAge.Migration
  alias AshAge.Query.Filter

  def keys(resource, nil), do: ResourceInfo.primary_key(resource)

  def keys(resource, identity) do
    if not identity.all_tenants? and ResourceInfo.multitenancy_strategy(resource) == :attribute do
      Enum.uniq([ResourceInfo.multitenancy_attribute(resource) | identity.keys])
    else
      identity.keys
    end
  end

  def filter(resource, identity) do
    predicates =
      [ResourceInfo.base_filter(resource), identity && identity.where]
      |> Enum.reject(&is_nil/1)

    with {:ok, filter} <-
           Ash.Filter.parse(resource, if(predicates == [], do: nil, else: [and: predicates])),
         :ok <- validate_filter(resource, filter) do
      {:ok, filter}
    end
  end

  def validate_filter(_resource, nil), do: :ok

  def validate_filter(resource, filter) do
    properties = Info.attribute_map(resource)

    if Enum.all?(Ash.Filter.list_refs(filter), &stored_ref?(&1, properties)) do
      :ok
    else
      {:error, :requires_stored_attributes}
    end
  end

  defp stored_ref?(%{attribute: %Attribute{name: name}, relationship_path: []}, properties),
    do: Map.has_key?(properties, name)

  defp stored_ref?(_ref, _properties), do: false

  def index_name(resource, identity) do
    label = resource |> Info.label() |> Migration.validate_identifier!()
    key = if identity, do: <<1>> <> Atom.to_string(identity.name), else: <<0>>

    digest =
      :crypto.hash(:sha256, [label, <<0>>, key])
      |> Base.encode16(case: :lower)
      |> binary_part(0, 24)

    "ash_age_#{String.slice(label, 0, 24)}_#{digest}"
  end

  def constraint_fields(resource, constraint) do
    case Enum.find(
           [nil | ResourceInfo.identities(resource)],
           &(index_name(resource, &1) == constraint)
         ) do
      nil ->
        if index_name(resource, nil) == constraint do
          {Enum.take(keys(resource, nil), 1), "has already been taken"}
        end

      identity ->
        fields = identity.field_names || Enum.take(identity.keys, 1)
        {List.wrap(fields), identity.message || "has already been taken"}
    end
  end

  def indexes(resource, graph, opts \\ []) do
    graph = Migration.validate_identifier!(graph)
    label = resource |> Info.label() |> Migration.validate_identifier!()
    properties = Info.attribute_map(resource)

    [nil | ResourceInfo.identities(resource)]
    |> Enum.reject(&(is_nil(&1) and keys(resource, nil) == []))
    |> Enum.map(&index(resource, graph, label, properties, &1, opts))
  end

  defp index(resource, graph, label, properties, identity, opts) do
    name = index_name(resource, identity)
    keys = keys(resource, identity)
    if keys == [], do: raise(ArgumentError, "an AGE identity must declare at least one key")

    columns = Enum.map_join(keys, ", ", &index_key(properties, &1))
    where = index_predicate(resource, identity, properties)
    nulls = if identity && !identity.nils_distinct?, do: " NULLS NOT DISTINCT", else: ""
    exists = if opts[:if_not_exists], do: " IF NOT EXISTS", else: ""

    %{
      create: """
      DO $ash_age_identity$
      BEGIN
        CREATE UNIQUE INDEX#{exists} "#{name}" ON "#{graph}"."#{label}"
          USING btree (#{columns})#{nulls}#{where};
      EXCEPTION WHEN unique_violation THEN
        RAISE EXCEPTION USING ERRCODE = '23505',
          MESSAGE = 'cannot create identity index #{name}: #{graph}.#{label} contains duplicate keys';
      END;
      $ash_age_identity$
      """,
      drop: ~s|DROP INDEX "#{graph}"."#{name}"|
    }
  end

  defp index_key(properties, key) do
    case Map.fetch(properties, key) do
      {:ok, property} -> "(" <> Filter.index_property(property) <> ")"
      :error -> raise ArgumentError, "AGE identity key #{inspect(key)} must be a stored attribute"
    end
  end

  defp index_predicate(_resource, nil, _properties), do: ""

  defp index_predicate(resource, identity, properties) do
    with {:ok, filter} <- filter(resource, identity),
         {:ok, sql} <- Filter.index_predicate(filter, properties) do
      if sql == "", do: "", else: " WHERE (#{sql})"
    else
      {:error, _} ->
        raise ArgumentError,
              "identity #{inspect(identity.name)} on #{inspect(resource)} requires a supported AGE filter on stored attributes"
    end
  end
end
