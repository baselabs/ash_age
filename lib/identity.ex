# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Identity do
  @moduledoc false

  alias Ash.Resource.Attribute
  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAge.DataLayer.Info
  alias AshAge.Migration
  alias AshAge.Query.Filter
  alias Spark.Dsl.Entity
  alias Spark.Dsl.Extension
  alias Spark.Error.DslError
  alias Spark.Options

  @index_options Options.new!(if_not_exists: [type: :boolean, default: false])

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
    options = Options.validate!(opts, @index_options)
    graph = Migration.validate_identifier!(graph)
    label = resource |> Info.label() |> Migration.validate_identifier!()
    properties = Info.attribute_map(resource)

    [nil | ResourceInfo.identities(resource)]
    |> Enum.reject(&(is_nil(&1) and keys(resource, nil) == []))
    |> Enum.map(&index(resource, graph, label, properties, &1, options[:if_not_exists]))
  end

  defp index(resource, graph, label, properties, identity, if_not_exists?) do
    name = index_name(resource, identity)
    keys = keys(resource, identity)
    validate_keys!(resource, identity, keys, properties)

    columns =
      Enum.map_join(keys, ", ", fn key ->
        "(" <> Filter.index_property(Map.fetch!(properties, key)) <> ")"
      end)

    where = index_predicate(resource, identity, properties)
    nulls = if identity && !identity.nils_distinct?, do: " NULLS NOT DISTINCT", else: ""
    exists = if if_not_exists?, do: " IF NOT EXISTS", else: ""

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

  defp validate_keys!(resource, identity, [], _properties) do
    raise identity_error(resource, identity, "an AGE identity must declare at least one key")
  end

  defp validate_keys!(resource, identity, keys, properties) do
    case Enum.reject(keys, &Map.has_key?(properties, &1)) do
      [] ->
        :ok

      unstored ->
        raise identity_error(
                resource,
                identity,
                "AGE identity keys #{inspect(unstored)} must be stored attributes"
              )
    end
  end

  defp identity_error(resource, nil, message) do
    DslError.exception(
      module: resource,
      path: [:age, :skip],
      location: Extension.get_opt_anno(resource, [:age], :skip),
      message: message
    )
  end

  defp identity_error(resource, identity, message) do
    DslError.exception(
      module: resource,
      path: [:identities, identity.name],
      location: Entity.anno(identity),
      message: message
    )
  end

  defp index_predicate(_resource, nil, _properties), do: ""

  defp index_predicate(resource, identity, properties) do
    with {:ok, filter} <- filter(resource, identity),
         {:ok, sql} <- Filter.index_predicate(filter, properties) do
      if sql == "", do: "", else: " WHERE (#{sql})"
    else
      {:error, _} ->
        raise identity_error(
                resource,
                identity,
                "identity #{inspect(identity.name)} requires a supported AGE filter " <>
                  "on stored attributes"
              )
    end
  end
end
