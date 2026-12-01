# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.Verifiers.ValidateEdge do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias Ash.Resource.Change
  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAge.Changes.{CreateEdge, DestroyEdge, EdgeCypher}
  alias AshAge.DataLayer.Info
  alias AshAge.Edge
  alias AshAge.Migration
  alias Spark.Dsl.Entity
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl) do
    module = Verifier.get_persisted(dsl, :module)
    edges = Enum.filter(Info.edges(dsl), &match?(%Edge{}, &1))
    edges_by_name = Map.new(edges, &{&1.name, &1})

    errors =
      Enum.flat_map(edges, &verify_edge(dsl, module, &1)) ++
        Enum.flat_map(ResourceInfo.actions(dsl), &verify_action(dsl, module, &1, edges_by_name))

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp verify_edge(dsl, module, edge) do
    relationship = ResourceInfo.relationship(dsl, edge.name)

    case edge_error(dsl, module, edge, relationship) do
      nil ->
        []

      message ->
        [
          DslError.exception(
            module: module,
            path: [:age, :edge, edge.name],
            location: Entity.anno(edge),
            message: message
          )
        ]
    end
  end

  defp edge_error(dsl, module, edge, relationship) do
    invalid = Enum.find([edge.label | edge.properties], &(not Migration.identifier?(&1)))
    destination = if edge.destination == module, do: dsl, else: edge.destination

    cond do
      invalid ->
        "edge #{inspect(edge.name)} has an invalid AGE identifier #{inspect(invalid)}. " <>
          "Must start with a letter or underscore and contain only alphanumeric " <>
          "characters and underscores."

      is_nil(relationship) ->
        "edge #{inspect(edge.name)} must name a declared Ash relationship"

      edge.destination != relationship.destination ->
        "edge destination must match the destination of relationship #{inspect(edge.name)}"

      edge.destination != module and not shared_storage?(dsl, edge.destination) ->
        "edge endpoints must share one AGE repo and graph scope"

      not match?([_], ResourceInfo.primary_key(destination)) ->
        "edge destinations must have a single-attribute primary key"

      true ->
        nil
    end
  end

  defp shared_storage?(dsl, destination) do
    ResourceInfo.resource?(destination) and EdgeCypher.shared_storage?(dsl, destination)
  end

  defp verify_action(dsl, module, action, edges) do
    dsl
    |> ResourceInfo.action_changes(action)
    |> Enum.flat_map(&verify_change(module, action, &1, edges))
  end

  defp verify_change(module, action, %Change{change: {change, opts}} = declaration, edges)
       when change in [CreateEdge, DestroyEdge] do
    case change_error(change, opts, edges, action.arguments) do
      nil ->
        []

      message ->
        [
          DslError.exception(
            module: module,
            path: [:actions, action.type, action.name, :change],
            location: Entity.anno(declaration),
            message: message
          )
        ]
    end
  end

  defp verify_change(_module, _action, _declaration, _edges), do: []

  defp change_error(change, opts, edges, arguments) do
    case change.init(opts) do
      {:ok, opts} -> reference_error(opts, edges, arguments)
      {:error, message} -> message
    end
  end

  defp reference_error(opts, edges, arguments) do
    cond do
      not Map.has_key?(edges, opts[:edge]) ->
        "no edge #{inspect(opts[:edge])} is declared in the age section"

      not Enum.any?(arguments, &(&1.name == opts[:to])) ->
        "to: #{inspect(opts[:to])} must name a declared action argument"

      true ->
        nil
    end
  end
end
