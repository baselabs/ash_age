# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Multitenancy do
  @moduledoc """
  Resolves the AGE graph name for a `:context`-multitenant resource + tenant.

  The resolved name is a Postgres schema (AGE graph), so it must be a valid AGE
  identifier, at most 63 bytes, injective (distinct tenants map to distinct
  graphs — a hard isolation invariant), and deterministic.

  Default two-branch encoder:

    * **pass-through** — a tenant whose stringified form is identifier-body-clean
      (`[A-Za-z0-9_]+`) becomes `"t_" <> tenant`; the `t_` prefix supplies the
      required letter start, so a leading digit (ULID, integer id) is fine. Keeps
      ULID/integer/slug tenants readable.
    * **encode** — any other tenant (hyphens/exotic, e.g. a UUID) becomes
      `"g" <> Base.encode32(tenant, :lower, no-padding)`; alphabet `[a-z2-7]` is
      all valid, the `g` prefix guarantees a letter start, and a 36-byte UUID
      string fits at 59 bytes.

  Injectivity: branch A always starts `t`, branch B always starts `g`, so the two
  namespaces are disjoint; each branch is a constant prefix over an injective
  input. Anything that will not fit 63 bytes fails **closed** with a value-free
  error, steering the host to the `tenant_graph` MFA override. Injectivity is over
  the *stringified* tenant (integer `42` and string `"42"` collide) — harmless in
  a homogeneous tenant space; the MFA is the escape hatch otherwise.
  """
  alias Ash.Error.Invalid.TenantRequired
  alias Ash.Error.Query.InvalidFilterValue
  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAge.DataLayer.Info
  alias AshAge.Type.Cast

  @max_bytes 63
  @identifier_body ~r/\A[A-Za-z0-9_]+\z/
  @identifier_full ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  @doc """
  Returns the AGE graph name for `resource` and `tenant`.

  Uses the resource's `tenant_graph` MFA if configured, otherwise the default
  two-branch encoder. Always returns a valid AGE identifier or raises a
  value-free `ArgumentError` (fail-closed).
  """
  @spec graph_name(Ash.Resource.t(), term()) :: String.t()
  def graph_name(resource, tenant) do
    case Info.tenant_graph(resource) do
      nil -> default_encode(tenant)
      {m, f, a} -> validate_mfa!(apply(m, f, [tenant | a]))
    end
  end

  @doc false
  def graph(resource, tenant) do
    case ResourceInfo.multitenancy_strategy(resource) do
      :context when tenant in [nil, ""] -> {:error, TenantRequired.exception(resource: resource)}
      :context -> {:ok, graph_name(resource, tenant)}
      _ -> {:ok, Info.graph(resource)}
    end
  end

  @doc false
  # The input has already passed through Ash.ToTenant for this resource.
  def attribute_scope(resource, tenant, required? \\ false) do
    case ResourceInfo.multitenancy_strategy(resource) do
      :attribute when tenant in [nil, ""] and required? ->
        {:error, TenantRequired.exception(resource: resource)}

      :attribute when not is_nil(tenant) ->
        parse_discriminator(resource, tenant)

      _ ->
        {:ok, {nil, nil}}
    end
  end

  @doc false
  def rls_value(resource, normalized_tenant) do
    if Info.rls_guc(resource) do
      with {:ok, {_property, value}} <- attribute_scope(resource, normalized_tenant, true) do
        {:ok, value}
      end
    else
      {:ok, nil}
    end
  end

  defp parse_discriminator(resource, tenant) do
    attribute = ResourceInfo.multitenancy_attribute(resource)
    {type, constraints} = spec = Map.fetch!(Info.attribute_types(resource), attribute)
    {module, function, args} = ResourceInfo.multitenancy_parse_attribute(resource)
    parsed = apply(module, function, [tenant | args])

    case Ash.Type.cast_input(type, parsed, constraints) do
      {:ok, nil} ->
        {:error, TenantRequired.exception(resource: resource)}

      {:ok, value} ->
        {:ok, {Info.property(resource, attribute), Cast.serialize_value(value, spec)}}

      _ ->
        invalid_discriminator()
    end
  rescue
    _ -> invalid_discriminator()
  end

  defp invalid_discriminator do
    {:error, InvalidFilterValue.exception(message: "invalid graph tenant discriminator")}
  end

  defp default_encode(tenant) do
    str = to_string(tenant)
    passthrough = "t_" <> str

    cond do
      str == "" ->
        fail_closed!()

      Regex.match?(@identifier_body, str) and byte_size(passthrough) <= @max_bytes ->
        passthrough

      # Only the "dirty"/overflow branch needs base32 — compute it lazily here so
      # the passthrough hot path (ULID/integer/slug tenants) never pays for it.
      true ->
        encoded = "g" <> Base.encode32(str, case: :lower, padding: false)
        if byte_size(encoded) <= @max_bytes, do: encoded, else: fail_closed!()
    end
  end

  # The MFA output is a tenant-derived value; validate it here with a boolean
  # check and raise a REDACTED error rather than routing it through
  # `AshAge.Migration.validate_identifier!/1`, which echoes `inspect(name)`.
  defp validate_mfa!(name) when is_binary(name) do
    if Regex.match?(@identifier_full, name) and byte_size(name) <= @max_bytes do
      name
    else
      raise ArgumentError,
            "the tenant_graph MFA returned an invalid or too-long AGE identifier (value redacted)"
    end
  end

  defp validate_mfa!(_) do
    raise ArgumentError, "the tenant_graph MFA must return a String AGE identifier"
  end

  defp fail_closed! do
    raise ArgumentError,
          "could not derive a valid AGE graph identifier for the tenant within " <>
            "#{@max_bytes} bytes (tenant value redacted); configure a `tenant_graph` " <>
            "MFA for this tenant space"
  end
end
