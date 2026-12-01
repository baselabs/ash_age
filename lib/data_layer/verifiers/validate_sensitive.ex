# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.Verifiers.ValidateSensitive do
  @moduledoc """
  Raises a `Spark.Error.DslError` at compile verification when the
  `age do sensitive [...] end` classification cannot hold (Spark surfaces
  verifier errors as compiler diagnostics — build-blocking under
  `--warnings-as-errors`):

  - Every listed name is a declared attribute. A typo would silently
    protect nothing.
  - Every sensitive attribute is binary-storage-typed
    (`Ash.Type.storage_type == :binary`: app-side-encrypted bytes, `$age64$`
    round-trip) or listed in `skip` (never written to the graph).
  - The multitenancy discriminator is not sensitive. It is a plaintext
    selector by design: Ash core injects it as a plaintext filter/force-set,
    and ash_age holds no key material to encrypt it.
  - An `edge` `properties` key naming a sensitive attribute requires
    every same-named DECLARED action argument to be binary-storage-typed;
    otherwise the classified datum flows onto edges as plaintext through a
    same-named plaintext argument. (`AshAge.Changes.CreateEdge` enforces the
    runtime half for undeclared/injected arguments.)

  The verifier checks a TYPE SHAPE, not encryption: a `:binary` attribute
  holding plaintext bytes passes. Encrypting is the host app's obligation —
  ash_age cannot verify ciphertext.
  """
  use Spark.Dsl.Verifier

  alias AshAge.Edge
  alias AshAge.Type.Cast
  alias Spark.Dsl.Entity
  alias Spark.Dsl.Extension
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl_state) do
    case Verifier.get_option(dsl_state, [:age], :sensitive, []) do
      [] -> :ok
      sensitive -> do_verify(dsl_state, sensitive)
    end
  end

  defp do_verify(dsl_state, sensitive) do
    skip = Verifier.get_option(dsl_state, [:age], :skip, [])
    attributes = Verifier.get_entities(dsl_state, [:attributes])
    attr_by_name = Map.new(attributes, &{&1.name, &1})
    tenant_attr = Verifier.get_option(dsl_state, [:multitenancy], :attribute)

    with :ok <- known_attributes(dsl_state, sensitive, attr_by_name),
         :ok <- not_the_discriminator(dsl_state, sensitive, tenant_attr),
         :ok <- encrypted_or_skipped(dsl_state, sensitive, attr_by_name, skip) do
      edge_property_arguments(dsl_state, sensitive)
    end
  end

  defp known_attributes(dsl_state, sensitive, attr_by_name) do
    case Enum.reject(sensitive, &Map.has_key?(attr_by_name, &1)) do
      [] ->
        :ok

      unknown ->
        {:error,
         DslError.exception(
           module: Verifier.get_persisted(dsl_state, :module),
           path: [:age, :sensitive],
           location: Extension.get_opt_anno(dsl_state, [:age], :sensitive),
           message:
             "#{inspect(unknown)} in `sensitive` is not a declared attribute. " <>
               "A typo here would silently protect nothing, so it fails closed."
         )}
    end
  end

  defp not_the_discriminator(_dsl_state, _sensitive, nil), do: :ok

  defp not_the_discriminator(dsl_state, sensitive, tenant_attr) do
    if tenant_attr in sensitive do
      {:error,
       DslError.exception(
         module: Verifier.get_persisted(dsl_state, :module),
         path: [:age, :sensitive],
         location: Extension.get_opt_anno(dsl_state, [:age], :sensitive),
         message:
           "the multitenancy attribute #{inspect(tenant_attr)} cannot be `sensitive`: " <>
             "it is a plaintext selector by design (Ash core injects it as a plaintext " <>
             "filter and force-set; ash_age holds no key material to encrypt it)."
       )}
    else
      :ok
    end
  end

  defp encrypted_or_skipped(dsl_state, sensitive, attr_by_name, skip) do
    offender =
      Enum.find(sensitive, fn name ->
        attr = Map.fetch!(attr_by_name, name)
        name not in skip and not Cast.binary_storage?(attr.type, attr.constraints)
      end)

    case offender do
      nil ->
        :ok

      name ->
        {:error,
         DslError.exception(
           module: Verifier.get_persisted(dsl_state, :module),
           path: [:age, :sensitive],
           location: Extension.get_opt_anno(dsl_state, [:age], :sensitive),
           message:
             "sensitive attribute #{inspect(name)} must be binary-storage-typed or listed " <>
               "in `skip`. A sensitive attribute stored as plaintext defeats the " <>
               "classification; store app-side-encrypted bytes in a :binary-typed " <>
               "attribute, or skip it so it never reaches the graph."
         )}
    end
  end

  defp edge_property_arguments(dsl_state, sensitive) do
    edge_keys =
      dsl_state
      |> Verifier.get_entities([:age])
      |> Enum.filter(&match?(%Edge{}, &1))
      |> Enum.flat_map(& &1.properties)
      |> Enum.filter(&(&1 in sensitive))
      |> Enum.uniq()

    dsl_state
    |> Verifier.get_entities([:actions])
    |> Enum.find_value(&offending_argument(&1, edge_keys))
    |> verify_edge_argument(dsl_state)
  end

  defp verify_edge_argument(nil, _dsl_state), do: :ok

  defp verify_edge_argument({action, argument}, dsl_state) do
    {:error,
     DslError.exception(
       module: Verifier.get_persisted(dsl_state, :module),
       path: [:actions, action.type, action.name, :argument, argument.name],
       location: Entity.anno(argument),
       message:
         "edge property #{inspect(argument.name)} names a sensitive attribute, so every " <>
           "same-named action argument must be a binary-storage-typed declared " <>
           "action argument. " <>
           "Offending argument on action #{inspect(action.name)} would store it as plaintext. " <>
           "Retype it :binary or rename it."
     )}
  end

  defp offending_argument(action, edge_keys) do
    arguments = Map.get(action, :arguments) || []

    case Enum.find(arguments, &plaintext_argument?(&1, edge_keys)) do
      nil -> nil
      argument -> {action, argument}
    end
  end

  defp plaintext_argument?(argument, edge_keys) do
    argument.name in edge_keys and
      not Cast.binary_storage?(argument.type, argument.constraints)
  end
end
