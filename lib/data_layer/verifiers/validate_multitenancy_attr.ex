# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.Verifiers.ValidateMultitenancyAttr do
  @moduledoc """
  Raises a `Spark.Error.DslError` at compile verification when a resource using
  `:attribute` multitenancy lists the multitenancy attribute in
  `age do skip [...] end` (build-blocking under `--warnings-as-errors` — Spark
  emits verifier errors as compiler diagnostics).

  If the discriminator is skipped, ash_age never writes it as a graph property,
  so the tenant filter Ash core injects on reads silently matches nothing — a
  fail-open isolation hole with no runtime signal. This verifier turns that into
  a verifier error. It is additive to Ash's own `ValidateMultitenancy` (which
  checks the attribute exists); this closes only the skip-list hole.

  `rls_guc` must be a namespaced PostgreSQL custom setting and requires
  `:attribute` multitenancy — RLS scopes rows by a tenant property, whereas
  `:context` (graph-per-tenant) is already physical isolation — so it errors on a
  `:context` resource. And `rls_guc` is incompatible with `global? true`: a
  global (tenantless) read sets no GUC, so RLS would hide all rows; that
  combination is rejected rather than silently returning an empty result.

  Finally, it rejects an `:attribute` multitenancy discriminator whose type is
  binary-storage-typed, since the tenant filter is a plaintext comparator
  across the vertex filter, edge `$tenant` scoping, traverse per-hop scoping,
  and RLS text-cast paths, and a binary (tag-encoded) discriminator would scope
  those paths inconsistently.
  """
  use Spark.Dsl.Verifier

  alias AshAge.Migration
  alias AshAge.Type.Cast
  alias Spark.Dsl.Extension
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl_state) do
    strategy = Verifier.get_option(dsl_state, [:multitenancy], :strategy)
    attribute = Verifier.get_option(dsl_state, [:multitenancy], :attribute)
    global? = Verifier.get_option(dsl_state, [:multitenancy], :global?, false)
    skip = Verifier.get_option(dsl_state, [:age], :skip, [])
    rls_guc = Verifier.get_option(dsl_state, [:age], :rls_guc, nil)

    with :ok <- discriminator_not_skipped(dsl_state, strategy, attribute, skip),
         :ok <- discriminator_not_binary(dsl_state, strategy, attribute) do
      verify_rls_guc(dsl_state, rls_guc, strategy, global?)
    end
  end

  defp discriminator_not_skipped(dsl_state, strategy, attribute, skip) do
    if strategy == :attribute and attribute in skip do
      {:error, skip_error(dsl_state, attribute)}
    else
      :ok
    end
  end

  defp discriminator_not_binary(dsl_state, strategy, attribute) do
    if strategy == :attribute and binary_discriminator?(dsl_state, attribute) do
      {:error,
       DslError.exception(
         module: Verifier.get_persisted(dsl_state, :module),
         path: [:multitenancy, :attribute],
         location: Extension.get_opt_anno(dsl_state, [:multitenancy], :attribute),
         message:
           "the multitenancy attribute #{inspect(attribute)} must not be binary-storage-" <>
             "typed: the discriminator is a plaintext comparator across the vertex filter, " <>
             "edge $tenant scoping, traverse per-hop scoping, and RLS text-cast paths — a " <>
             "binary (tag-encoded) discriminator would scope those paths inconsistently."
       )}
    else
      :ok
    end
  end

  defp verify_rls_guc(_dsl, nil, _strategy, _global?), do: :ok

  defp verify_rls_guc(dsl, name, strategy, global?) do
    case rls_guc_error(name, strategy, global?) do
      nil ->
        :ok

      message ->
        {:error,
         DslError.exception(
           module: Verifier.get_persisted(dsl, :module),
           path: [:age, :rls_guc],
           location: Extension.get_opt_anno(dsl, [:age], :rls_guc),
           message: message
         )}
    end
  end

  defp rls_guc_error(name, strategy, global?) do
    cond do
      not Migration.guc?(name) ->
        ~s|`rls_guc` must be a namespaced PostgreSQL custom GUC such as "ash_age.tenant_id"|

      strategy != :attribute ->
        "`rls_guc` requires `:attribute` multitenancy. RLS scopes rows by a tenant " <>
          "property; `:context` (graph-per-tenant) is already physical isolation."

      global? ->
        "`rls_guc` is incompatible with `global? true`: a global (tenantless) read " <>
          "sets no GUC, so RLS hides all rows (fail-closed but empty). Use a " <>
          "BYPASSRLS connection for global/admin access, or drop `rls_guc`."

      true ->
        nil
    end
  end

  defp binary_discriminator?(dsl_state, attribute) do
    dsl_state
    |> Verifier.get_entities([:attributes])
    |> Enum.find(&(&1.name == attribute))
    |> case do
      nil -> false
      attr -> Cast.binary_storage?(attr.type, attr.constraints)
    end
  end

  defp skip_error(dsl_state, attribute) do
    DslError.exception(
      module: Verifier.get_persisted(dsl_state, :module),
      path: [:age, :skip],
      location: Extension.get_opt_anno(dsl_state, [:age], :skip),
      message:
        "The multitenancy attribute #{inspect(attribute)} must not appear in " <>
          "`age do skip [...]`. Skipping it means the tenant discriminator is never " <>
          "written to the graph, so the tenant filter Ash injects on reads matches " <>
          "nothing (fail-open isolation)."
    )
  end
end
