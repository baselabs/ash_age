defmodule AshAge.Changes.EdgeCypher do
  @moduledoc false
  # Shared, security-critical helpers for the edge change modules
  # (`AshAge.Changes.CreateEdge` / `DestroyEdge`). Both build parameterized edge
  # Cypher from the same endpoint identification, identifier validation, and
  # tenant-scoping rules; keeping that logic in ONE place prevents the two
  # modules' tenant/injection clauses from silently diverging (a divergence in
  # `tenant_where/1` would be a cross-tenant write hole). Same dependency level
  # as its callers (above the data layer): imports `Info` (L3) / `Migration` (L0).

  alias Ash.Error.Changes.InvalidRelationship
  alias Ash.Error.Invalid.TenantRequired
  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAge.Cypher.Parameterized
  alias AshAge.DataLayer
  alias AshAge.DataLayer.Info
  alias AshAge.Migration
  alias AshAge.Type.Cast

  @doc false
  # Wraps Parameterized.safe_build (the one home of the encode-failure rescue
  # classifier) so a non-JSON-encodable property/param fails closed as a
  # value-free tuple instead of a raise whose message embeds the bytes
  # (AGENTS.md rule 5), keeping the edge paths' string-reason error contract.
  def safe_build(graph, cypher, params, return_types) do
    case Parameterized.safe_build(graph, cypher, params, return_types) do
      {:ok, built} ->
        {:ok, built}

      {:error, :params_not_json_encodable} ->
        {:error, "edge parameters not JSON-encodable (raw binary in a non-binary-typed value?)"}
    end
  end

  @doc false
  # Resolves the named edge on the resource, raising if it isn't declared.
  def fetch_edge!(resource, name) do
    case Enum.find(Info.edges(resource), &(&1.name == name)) do
      %AshAge.Edge{} = edge -> edge
      nil -> raise ArgumentError, "no `edge #{inspect(name)}` declared on #{inspect(resource)}"
    end
  end

  @doc false
  # The resource's AGE vertex label, validated as an AGE identifier.
  def validated_label(resource), do: resource |> Info.label() |> Migration.validate_identifier!()

  @doc false
  # The destination's single-attribute primary key name, validated. Edge
  # destinations must have a single-attribute PK.
  def destination_pk!(resource) do
    case Ash.Resource.Info.primary_key(resource) do
      [single] -> single |> to_string() |> Migration.validate_identifier!()
      _ -> raise ArgumentError, "edge destinations must have a single-attribute primary key"
    end
  end

  @doc false
  # Destination endpoint values serialized by the DESTINATION RESOURCE's PK
  # attribute type — the `to:` argument's declared type does not govern the
  # stored wire form (spec C6). Resolves the PK and type spec ONCE for the
  # whole list (the edge write loops run once per destination; per-id
  # re-introspection was the S7-closeout O1 advisory). Single-attribute PK is
  # enforced by destination_pk! at the build site, so this match cannot fail.
  # Shared by CreateEdge and DestroyEdge for the same anti-divergence reason
  # as source_key/2.
  def serialize_destination_ids(destination, dest_ids) do
    [dest_pk_attr] = Ash.Resource.Info.primary_key(destination)
    spec = Map.get(Info.attribute_types(destination), dest_pk_attr)
    Enum.map(dest_ids, &Cast.serialize_value(&1, spec))
  end

  @doc false
  # A map of source PK field (string) => value, read from the PERSISTED record
  # (its original identity), not the pending changeset. Values are serialized by
  # the SOURCE RESOURCE's attribute types (binary-storage → tagged) so the WHERE
  # matches the stored wire form.
  def source_key(resource, record) do
    types = Info.attribute_types(resource)

    resource
    |> Ash.Resource.Info.primary_key()
    |> Map.new(fn f ->
      {to_string(f), Cast.serialize_value(Map.get(record, f), Map.get(types, f))}
    end)
  end

  @doc false
  # Builds the source WHERE clause (`a.<pk> = $src_<pk>`), each field validated
  # and each value bound as a `$param`. Returns `{clause, params}`.
  def source_where(src_key) do
    {clauses, params} =
      Enum.reduce(src_key, {[], %{}}, fn {field, value}, {clauses, params} ->
        field = Migration.validate_identifier!(field)
        key = "src_#{field}"
        {["a.`#{field}` = $#{key}" | clauses], Map.put(params, key, value)}
      end)

    {clauses |> Enum.reverse() |> Enum.join(" AND "), params}
  end

  @doc false
  def shared_storage?(source, destination) do
    source_context? = ResourceInfo.multitenancy_strategy(source) == :context
    dest_context? = ResourceInfo.multitenancy_strategy(destination) == :context

    Ash.DataLayer.data_layer(destination) == DataLayer and
      Info.repo(source) == Info.repo(destination) and
      source_context? == dest_context? and
      (source_context? or Info.graph(source) == Info.graph(destination))
  end

  @doc false
  def scoped_write(resource, edge, changeset, fun) do
    dest = edge.destination

    with true <- shared_storage?(resource, dest),
         {:ok, src_attr, src_value} <- attribute_scope(resource, changeset.to_tenant),
         dest_tenant = Ash.ToTenant.to_tenant(changeset.tenant, dest),
         {:ok, dest_attr, dest_value} <- attribute_scope(dest, dest_tenant),
         {:ok, graph} <- endpoint_graph(resource, changeset.to_tenant),
         {:ok, ^graph} <- endpoint_graph(dest, dest_tenant),
         {:ok, gucs} <- rls_settings(resource, src_value, dest, dest_value) do
      scope = {src_attr, dest_attr, src_value, dest_value}
      with_rls_settings(Info.repo(resource), gucs, fn -> fun.(graph, scope) end)
    else
      {:error, %TenantRequired{}} = error ->
        error

      _ ->
        {:error,
         InvalidRelationship.exception(
           relationship: edge.name,
           message: "edge endpoints must share one repo, graph and compatible tenant scope"
         )}
    end
  end

  defp endpoint_graph(resource, tenant) do
    case DataLayer.write_graph(resource, %{to_tenant: tenant}) do
      {:error, :tenant_required} -> {:error, TenantRequired.exception(resource: resource)}
      {:ok, graph} -> {:ok, graph}
    end
  end

  defp attribute_scope(resource, tenant) do
    case ResourceInfo.multitenancy_strategy(resource) do
      :attribute when is_nil(tenant) ->
        {:error, TenantRequired.exception(resource: resource)}

      :attribute ->
        attr = ResourceInfo.multitenancy_attribute(resource)
        spec = Map.fetch!(Info.attribute_types(resource), attr)
        {module, function, args} = ResourceInfo.multitenancy_parse_attribute(resource)
        value = apply(module, function, [tenant | args])
        {:ok, attr, Cast.serialize_value(value, spec)}

      _ ->
        {:ok, nil, nil}
    end
  end

  defp rls_settings(source, source_value, destination, destination_value) do
    case {Info.rls_guc(source), Info.rls_guc(destination)} do
      {nil, nil} -> {:ok, []}
      {guc, nil} -> {:ok, [{guc, source_value}]}
      {nil, guc} -> {:ok, [{guc, destination_value}]}
      {guc, guc} when source_value == destination_value -> {:ok, [{guc, source_value}]}
      {guc, guc} -> {:error, :incompatible_rls_settings}
      {src, dest} -> {:ok, [{src, source_value}, {dest, destination_value}]}
    end
  end

  defp with_rls_settings(_repo, [], fun), do: fun.()

  defp with_rls_settings(repo, [{guc, value} | settings], fun) do
    AshAge.with_tenant_rls(repo, guc, value, fn -> with_rls_settings(repo, settings, fun) end)
  end

  @doc false
  def tenant_where(nil), do: {"", %{}}

  def tenant_where({src_attr, dest_attr, src_value, dest_value}) do
    {src, src_params} = tenant_condition("a", src_attr, "tenant", src_value)
    {dest, dest_params} = tenant_condition("b", dest_attr, "dst_tenant", dest_value)
    {src <> dest, Map.merge(src_params, dest_params)}
  end

  defp tenant_condition(_node, nil, _param, _value), do: {"", %{}}

  defp tenant_condition(node, attr, param, value) do
    attr = Migration.validate_identifier!(attr)
    {" AND #{node}.`#{attr}` = $#{param}", %{param => value}}
  end
end
