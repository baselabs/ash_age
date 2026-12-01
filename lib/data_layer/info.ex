# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.Info do
  @moduledoc """
  Info functions for AGE data layer configuration.

  Reads AGE DSL options and the compiled property mappings for a resource.
  """

  alias Spark.Dsl.Extension

  @doc "Gets the graph name for a resource."
  @spec graph(Spark.Dsl.t() | Ash.Resource.t()) :: atom() | nil
  def graph(resource), do: Extension.get_opt(resource, [:age], :graph)

  @doc "Gets the repo for a resource."
  @spec repo(Spark.Dsl.t() | Ash.Resource.t()) :: module() | nil
  def repo(resource), do: Extension.get_opt(resource, [:age], :repo)

  @doc false
  def execution(resource, context \\ %{}, default \\ nil) do
    default =
      default || Process.get({__MODULE__, resource}) || %{repo: repo(resource), timeout: nil}

    options = context[:data_layer]
    action_timeout = get_in(context || %{}, [:action, Access.key(:timeout)])

    %{
      repo: options[:repo] || default.repo,
      timeout: options[:timeout] || action_timeout || default.timeout
    }
  end

  @doc false
  def changeset_execution(resource, changeset, default \\ nil) do
    execution = execution(resource, Map.get(changeset, :context), default)
    %{execution | timeout: Map.get(changeset, :timeout) || execution.timeout}
  end

  @doc false
  def with_transaction_execution(resource, execution, fun) do
    key = {__MODULE__, resource}
    previous = Process.put(key, execution)

    try do
      fun.()
    after
      if previous, do: Process.put(key, previous), else: Process.delete(key)
    end
  end

  @doc "Gets the label for a resource."
  @spec label(Ash.Resource.t()) :: atom() | String.t()
  def label(resource) do
    Extension.get_opt(resource, [:age], :label) || default_label(resource)
  end

  @doc "Gets attributes to skip."
  @spec skip(Spark.Dsl.t() | Ash.Resource.t()) :: [atom()]
  def skip(resource), do: Extension.get_opt(resource, [:age], :skip, [])

  @doc "Gets the sensitive-classified attribute names (default [])."
  @spec sensitive(Spark.Dsl.t() | Ash.Resource.t()) :: [atom()]
  def sensitive(resource), do: Extension.get_opt(resource, [:age], :sensitive, [])

  @doc "Gets the tenant_graph MFA override for a resource, or nil."
  @spec tenant_graph(Spark.Dsl.t() | Ash.Resource.t()) :: {module(), atom(), list()} | nil
  def tenant_graph(resource), do: Extension.get_opt(resource, [:age], :tenant_graph, nil)

  @doc "Gets the RLS GUC name for a resource, or nil (RLS not enabled)."
  @spec rls_guc(Spark.Dsl.t() | Ash.Resource.t()) :: String.t() | nil
  def rls_guc(resource), do: Extension.get_opt(resource, [:age], :rls_guc, nil)

  @doc "Gets the configured edge entities for a resource."
  @spec edges(Spark.Dsl.t() | Ash.Resource.t()) :: [struct()]
  def edges(resource), do: Extension.get_entities(resource, [:age])

  @doc "Gets the attribute map for a resource (name → graph property name)."
  @spec attribute_map(Spark.Dsl.t() | Ash.Resource.t()) :: %{atom() => String.t()}
  def attribute_map(resource), do: Extension.get_persisted(resource, :age_attribute_map, %{})

  @doc false
  def property_map(resource), do: Extension.get_persisted(resource, :age_property_map, %{})

  @doc false
  def property(resource, name), do: Map.fetch!(attribute_map(resource), name)

  @doc false
  def reference_property(nil, attr), do: to_string(Map.get(attr, :source) || attr.name)
  def reference_property(resource, attr), do: property(resource, attr.name)

  @doc false
  def parameter_reservations(resource),
    do: Extension.get_persisted(resource, :age_parameter_reservations, %{})

  @doc "Gets the attribute types and their declared constraints."
  @spec attribute_types(Spark.Dsl.t() | Ash.Resource.t()) ::
          %{atom() => {Ash.Type.t(), keyword()}}
  def attribute_types(resource), do: Extension.get_persisted(resource, :age_attribute_types, %{})

  defp default_label(resource) do
    resource
    |> Module.split()
    |> List.last()
  end
end
