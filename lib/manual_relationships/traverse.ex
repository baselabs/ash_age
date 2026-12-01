defmodule AshAge.ManualRelationships.Traverse do
  @moduledoc """
  Bounded variable-length graph traversal as an Ash manual relationship.

      has_many :descendants, MyApp.Node do
        manual {AshAge.ManualRelationships.Traverse,
                edge_label: :PARENT_OF, direction: :outgoing, max_depth: 3, min_depth: 1}
      end

  The traversal collects source and destination primary keys. The prepared Ash
  destination query resolves those keys with its filters, sort and authorization
  before results are grouped by source and reduced to the relationship's
  cardinality. Cypher returns one row per path so telemetry can report traversal
  fan-out and the final destination count separately. Direction comes from
  `direction` (`:both` is undirected). Tenancy is FAIL-CLOSED: `:context` resolves
  a per-tenant graph; `:attribute` scopes EVERY node on the path via a fixed-length
  UNION expansion — one basic-MATCH branch per length in `min..max`, each binding
  every node (`a`, unlabeled intermediates `m1..m(len-1)`, `b`) and AND-ing
  `<node>.<attr> = $tenant`, the branches UNIONed (`UNWIND` repeated per branch).
  This AGE build's Cypher parser rejects a bound path variable + `ALL(n IN nodes(p)
  WHERE …)` (probe P-S5b), so the per-hop predicate is unavailable; the UNION
  expansion is the equivalent, probe-validated (P-S5b-UNION) scoping. Values reach
  Cypher only as parameters; every identifier is `validate_identifier!`-checked.
  """
  @behaviour Ash.Resource.ManualRelationship

  alias Ash.Resource.ManualRelationship.Context
  alias AshAge.Cypher.Parameterized
  alias AshAge.DataLayer
  alias AshAge.DataLayer.Info
  alias AshAge.Errors.QueryFailed
  alias AshAge.Migration
  alias AshAge.Multitenancy
  alias AshAge.Telemetry
  alias AshAge.Type.{Agtype, Cast}
  alias Ecto.Adapters.SQL

  @impl true
  def select(_opts), do: []

  @impl true
  def load([], _opts, _context), do: {:ok, %{}}

  def load(records, opts, %Context{} = context) do
    source = context.relationship.source
    dest = context.relationship.destination
    card = context.relationship.cardinality
    {_edge_label, direction, _min_depth, max_depth} = opts_tuple = validate_opts!(opts)

    Telemetry.span(
      :traverse,
      %{resource: source, multitenancy: strategy(source), direction: direction},
      fn ->
        {result, row_count} = do_load(records, context, source, dest, card, opts_tuple)

        {result, stop_meta(result, row_count, max_depth)}
      end
    )
  end

  @doc false
  # Validates the manual opts. Raises a value-free ArgumentError on any bad value
  # (config/programmer error → surfaces as a :traverse :exception event). Returns
  # {edge_label_atom, direction, min_depth, max_depth}.
  def validate_opts!(opts) do
    edge_label =
      Keyword.get(opts, :edge_label) || raise ArgumentError, "traverse requires :edge_label"

    _ = Migration.validate_identifier!(edge_label)
    direction = Keyword.get(opts, :direction, :outgoing)

    unless direction in [:outgoing, :incoming, :both],
      do: raise(ArgumentError, "traverse :direction must be :outgoing | :incoming | :both")

    max_depth = Keyword.get(opts, :max_depth)
    min_depth = Keyword.get(opts, :min_depth, 1)

    unless is_integer(max_depth) and max_depth >= 1,
      do:
        raise(
          ArgumentError,
          "traverse :max_depth must be an integer >= 1 (unbounded `*` is forbidden)"
        )

    unless is_integer(min_depth) and min_depth >= 1 and min_depth <= max_depth,
      do:
        raise(
          ArgumentError,
          "traverse :min_depth must be an integer with 1 <= min_depth <= max_depth"
        )

    {edge_label, direction, min_depth, max_depth}
  end

  defp do_load(
         records,
         context,
         source,
         dest,
         card,
         {edge_label, direction, min_depth, max_depth}
       ) do
    with {:ok, graph} <- resolve_graph(source, dest, context.tenant),
         {:ok, tenant_attr, tenant} <- resolve_tenant(source, dest, context.tenant) do
      src_pkey = Ash.Resource.Info.primary_key(source)
      src_types = Info.attribute_types(source)
      dest_pkey = Ash.Resource.Info.primary_key(dest)
      ids = Enum.uniq(Enum.map(records, &encode_id(&1, src_pkey, src_types)))

      spec = %{
        direction: direction,
        edge_label: edge_label,
        min_depth: min_depth,
        max_depth: max_depth,
        src_label: Info.label(source),
        dest_label: Info.label(dest),
        src_pkey: src_pkey,
        dest_pkey: dest_pkey,
        tenant_attr: tenant_attr,
        tenant: tenant,
        per_hop_scope?: not is_nil(tenant_attr),
        ids: ids
      }

      {cypher, params} = build_traverse(spec)
      repo = Info.repo(source)

      with {:ok, {sql, pg_params}} <-
             Parameterized.safe_build(graph, cypher, params, return_types(src_pkey, dest_pkey)),
           {:ok, %{rows: rows}} <- scoped_query(source, context.tenant, repo, sql, pg_params) do
        sources_by_destination =
          candidate_keys(rows, src_pkey, src_types, dest_pkey, Info.attribute_types(dest))

        result = load_destinations(sources_by_destination, dest_pkey, card, context)
        {result, length(rows)}
      else
        {:error, error} ->
          {{:error, wrap_traverse_error(error)}, 0}
      end
    else
      # fail-closed graph/tenant resolution short-circuit — no rows transferred.
      {:error, _} = error -> {error, 0}
    end
  end

  @doc false
  # Normalizes the error branch of the with_rls-unwrapped result. unwrap_rls/2
  # already builds a %QueryFailed{} for the blank-tenant / set_config-rollback
  # sentinels; pass THAT through verbatim (never re-wrap/re-redact). Every other
  # term is a raw DB error — a %Postgrex.Error{} from SQL.query (RLS-off path, or
  # the query after the GUC is set) or a %DBConnection.*{} — and gets redacted.
  # Matching %QueryFailed{} (not the broad %{__exception__: true}) is deliberate:
  # a raw %Postgrex.Error{} is itself an exception, so the broad guard would leak
  # it un-redacted, echoing Postgres DETAIL (offending values) to the caller.
  def wrap_traverse_error(%QueryFailed{} = exception), do: exception

  def wrap_traverse_error(error),
    do: QueryFailed.exception(query: "AGE traversal", reason: DataLayer.redact_db_error(error))

  # Routes the read through with_rls so an rls_guc source sets the GUC on a
  # pinned connection before the traversal runs (defense-in-depth alongside
  # the :attribute UNION scoping). The tenant is the RLS tenant — the same
  # :attribute discriminator value the resource's RLS policy compares against,
  # and the same value scoped in the UNION. For a non-RLS source with_rls runs
  # the fun verbatim, so the behavior is byte-identical to pre-S6.
  defp scoped_query(source, tenant, repo, sql, pg_params) do
    DataLayer.unwrap_rls(
      DataLayer.with_rls(source, tenant, repo, fn ->
        SQL.query(repo, sql, pg_params, log: false, telemetry_event: false)
      end),
      source
    )
  end

  # --- graph + tenant resolution (fail-closed) ---

  defp resolve_graph(source, dest, tenant) do
    with true <- Info.repo(source) == Info.repo(dest),
         {:ok, graph} <- endpoint_graph(source, tenant),
         {:ok, ^graph} <- endpoint_graph(dest, tenant) do
      {:ok, graph}
    else
      {:error, _} = error ->
        error

      _ ->
        {:error,
         QueryFailed.exception(
           query: "AGE traversal",
           reason: "traversal endpoints must share one AGE repo and graph"
         )}
    end
  end

  defp endpoint_graph(resource, tenant) do
    if strategy(resource) == :context do
      tenant = Ash.ToTenant.to_tenant(tenant, resource)

      case blank_tenant(tenant) do
        :blank -> {:error, tenant_required()}
        :ok -> {:ok, Multitenancy.graph_name(resource, tenant)}
      end
    else
      {:ok, Info.graph(resource)}
    end
  end

  # Per-hop scoping fires when EITHER endpoint is :attribute-multitenant (spec
  # §5.1 step 6 / §5.2: "if source/dest strategy :attribute … never omit the
  # filter"). Keying on `dest` alone left a source-:attribute / dest-non-:attribute
  # config unscoped — an unscoped read of the shared multi-tenant graph.
  defp resolve_tenant(source, dest, tenant) do
    case scope_decision(strategy(source), attr(source), strategy(dest), attr(dest)) do
      :none -> {:ok, nil, nil}
      {:error, :mixed_attribute} -> {:error, mixed_attribute_error()}
      {:ok, scope_attr} -> attribute_scope(scope_attr, tenant)
    end
  end

  @doc false
  # Pure per-hop-scope decision from both endpoints' strategies/attrs (unit seam):
  #   :none                    — no :attribute endpoint, no scoping.
  #   {:ok, attr}              — scope every path node by `attr` ($tenant).
  #   {:error, :mixed_attribute} — both endpoints :attribute with DIFFERENT
  #     discriminators. A single UNION scope covers all path nodes with ONE attr,
  #     so it cannot honor two discriminator dimensions at once (and Ash carries
  #     one tenant value per load); fail closed rather than scope by the wrong
  #     attribute. Same-discriminator (the self-referential norm) scopes normally.
  def scope_decision(src_strategy, src_attr, dest_strategy, dest_attr) do
    cond do
      src_strategy == :attribute and dest_strategy == :attribute and src_attr != dest_attr ->
        {:error, :mixed_attribute}

      dest_strategy == :attribute ->
        {:ok, dest_attr}

      src_strategy == :attribute ->
        {:ok, src_attr}

      true ->
        :none
    end
  end

  defp attr(resource) do
    if strategy(resource) == :attribute do
      to_string(Ash.Resource.Info.multitenancy_attribute(resource))
    end
  end

  defp attribute_scope(scope_attr, tenant) do
    case blank_tenant(tenant) do
      :blank -> {:error, tenant_required()}
      :ok -> {:ok, scope_attr, tenant}
    end
  end

  defp mixed_attribute_error,
    do:
      QueryFailed.exception(
        query: "AGE traversal",
        reason: "traversal across resources with different multitenancy attributes is unsupported"
      )

  defp blank_tenant(t) when t in [nil, ""], do: :blank
  defp blank_tenant(_), do: :ok

  defp tenant_required,
    do: QueryFailed.exception(query: "AGE traversal", reason: "multitenancy tenant required")

  # --- pure Cypher builder (unit-tested) ---

  @doc false
  def build_traverse(spec) do
    edge_label = Migration.validate_identifier!(spec.edge_label)
    src_label = Migration.validate_identifier!(spec.src_label)
    dest_label = Migration.validate_identifier!(spec.dest_label)
    src_match = src_match(spec.src_pkey)

    projection =
      Enum.join(
        [key_projection(spec.src_pkey, "a", "s"), key_projection(spec.dest_pkey, "b", "d")],
        ", "
      )

    if spec.per_hop_scope? do
      # :attribute — AGE lacks ALL(nodes(p)) (probe P-S5b), so expand to a
      # fixed-length UNION: one basic-MATCH branch per length, every node scoped
      # to $tenant, UNWIND repeated per branch (P-S5b-UNION validated this shape).
      # UNION ALL (not UNION) preserves per-path fan-out across branches so
      # `row_count` stays pre-dedup; key pairs are deduplicated after the query.
      attr = Migration.validate_identifier!(spec.tenant_attr)

      cypher =
        Enum.map_join(spec.min_depth..spec.max_depth, " UNION ALL ", fn len ->
          union_branch(
            spec.direction,
            src_label,
            dest_label,
            edge_label,
            len,
            attr,
            src_match,
            projection
          )
        end)

      {cypher, %{"ids" => spec.ids, "tenant" => spec.tenant}}
    else
      # :context / no multitenancy — the P-S5a-proven single variable-length MATCH.
      pattern =
        pattern(spec.direction, src_label, dest_label, edge_label, spec.min_depth, spec.max_depth)

      cypher =
        "UNWIND $ids AS sid " <>
          "MATCH #{pattern} " <>
          "WHERE #{src_match} " <>
          "RETURN #{projection}"

      {cypher, %{"ids" => spec.ids}}
    end
  end

  defp pattern(:incoming, src, dest, label, min, max),
    do: "(a:#{src})<-[:#{label}*#{min}..#{max}]-(b:#{dest})"

  defp pattern(:both, src, dest, label, min, max),
    do: "(a:#{src})-[:#{label}*#{min}..#{max}]-(b:#{dest})"

  defp pattern(_outgoing, src, dest, label, min, max),
    do: "(a:#{src})-[:#{label}*#{min}..#{max}]->(b:#{dest})"

  # One fixed-length UNION branch: an explicit `len`-edge chain a→m1→…→b with
  # (len-1) unlabeled intermediates, every node AND-scoped to $tenant. UNWIND is
  # repeated per branch because AGE requires each UNION query part self-contained.
  defp union_branch(direction, src, dest, label, len, attr, src_match, projection) do
    {chain, node_vars} = fixed_chain(direction, src, dest, label, len)
    # Node refs are backtick-quoted (Filter.prop_ref discipline): a tenant
    # discriminator named with a Cypher keyword must not emit a bare ref.
    scope = Enum.map_join(node_vars, " AND ", fn v -> "#{v}.`#{attr}` = $tenant" end)

    "UNWIND $ids AS sid " <>
      "MATCH #{chain} " <>
      "WHERE #{src_match} AND #{scope} " <>
      "RETURN #{projection}"
  end

  # Builds a fixed `len`-edge chain and the list of node variables to scope.
  # len == 1 => "(a:src)<edge>(b:dest)", vars [a, b]; len == 3 =>
  # "(a:src)<edge>(m1)<edge>(m2)<edge>(b:dest)", vars [a, m1, m2, b].
  defp fixed_chain(direction, src, dest, label, len) do
    inter = if len > 1, do: Enum.map(1..(len - 1), &"m#{&1}"), else: []
    vars = ["a" | inter] ++ ["b"]

    decorated =
      Enum.map(vars, fn
        "a" -> "(a:#{src})"
        "b" -> "(b:#{dest})"
        v -> "(#{v})"
      end)

    {Enum.join(decorated, edge_fragment(direction, label)), vars}
  end

  defp edge_fragment(:incoming, label), do: "<-[:#{label}]-"
  defp edge_fragment(:both, label), do: "-[:#{label}]-"
  defp edge_fragment(_outgoing, label), do: "-[:#{label}]->"

  defp src_match(src_pkey) do
    Enum.map_join(src_pkey, " AND ", fn f ->
      f = f |> to_string() |> Migration.validate_identifier!()
      "a.`#{f}` = sid.`#{f}`"
    end)
  end

  defp key_projection(pkey, node, prefix) do
    pkey
    |> Enum.with_index(1)
    |> Enum.map_join(", ", fn {field, index} ->
      field = Migration.validate_identifier!(field)
      "#{node}.`#{field}` AS #{prefix}#{index}"
    end)
  end

  defp return_types(src_pkey, dest_pkey) do
    key_return_types(src_pkey, "s") ++ key_return_types(dest_pkey, "d")
  end

  defp key_return_types(pkey, prefix) do
    pkey
    |> Enum.with_index(1)
    |> Enum.map(fn {_field, index} -> {"#{prefix}#{index}", :agtype} end)
  end

  @doc false
  def candidate_keys(rows, src_pkey, src_types, dest_pkey, dest_types) do
    src_count = length(src_pkey)

    Enum.reduce(rows, %{}, fn row, acc ->
      {src_cols, dest_cols} = Enum.split(row, src_count)
      source = decode_key(src_cols, src_pkey, src_types)
      destination = decode_key(dest_cols, dest_pkey, dest_types)
      Map.update(acc, destination, MapSet.new([source]), &MapSet.put(&1, source))
    end)
  end

  defp decode_key(cols, pkey, types) do
    Map.new(Enum.zip(pkey, cols), fn {field, col} ->
      {field, Cast.coerce_value(Agtype.decode(col), Map.get(types, field))}
    end)
  end

  defp load_destinations(sources_by_destination, _pkey, _card, _context)
       when map_size(sources_by_destination) == 0,
       do: {:ok, %{}}

  defp load_destinations(sources_by_destination, pkey, card, context) do
    %{query: query, actor: actor, authorize?: authorize?, domain: domain, tenant: tenant} = context

    scoped_query =
      query
      |> Ash.Query.unset([:limit, :offset, :page])
      |> Ash.Query.ensure_selected(pkey)
      |> Ash.Query.do_filter(candidate_filter(pkey, Map.keys(sources_by_destination)))

    with {:ok, destinations} <-
           Ash.unpaginated_read(scoped_query,
             actor: actor,
             authorize?: authorize?,
             domain: domain,
             tenant: tenant,
             tracer: context.tracer
           ) do
      {:ok, group_destinations(destinations, sources_by_destination, pkey, query, card)}
    end
  end

  defp candidate_filter([field], keys), do: [{field, [in: Enum.map(keys, &Map.fetch!(&1, field))]}]
  defp candidate_filter(_pkey, keys), do: [or: Enum.map(keys, &Map.to_list/1)]

  defp group_destinations(destinations, sources_by_destination, pkey, query, card) do
    destinations
    |> Enum.reduce(%{}, fn record, groups ->
      sources = Map.get(sources_by_destination, Map.take(record, pkey), [])

      Enum.reduce(sources, groups, fn source, groups ->
        Map.update(groups, source, [record], &[record | &1])
      end)
    end)
    |> Map.new(fn {source, records} ->
      records = records |> Enum.reverse() |> Enum.drop(query.offset || 0)
      records = if query.limit, do: Enum.take(records, query.limit), else: records
      {source, cardinalize(records, card)}
    end)
  end

  defp cardinalize(records, :one), do: List.first(records)
  defp cardinalize(records, :many), do: records

  # --- helpers ---

  # One `$ids` entry: source-PK fields stringified and serialized by attribute
  # type (Cast.serialize_value/2) so the param matches the STORED form — binary
  # PKs are `$age64$`-tagged, date/datetime PKs ISO8601 (S7). The RETURN side
  # coerces back via Cast.coerce_value/2, preserving the F3 raw-record-value key.
  defp encode_id(record, src_pkey, src_types) do
    Map.new(src_pkey, fn field ->
      {to_string(field), Cast.serialize_value(Map.get(record, field), Map.get(src_types, field))}
    end)
  end

  defp strategy(resource), do: Ash.Resource.Info.multitenancy_strategy(resource)

  # `row_count` is the raw pre-dedup rows returned by SQL.query — a genuine
  # fan-out signal because the emitted Cypher uses no SQL DISTINCT (UNION ALL for
  # the :attribute branches); `destination_count` is the Elixir-deduped/
  # cardinalized total (§5.4).
  defp stop_meta({:ok, map}, row_count, max_depth) do
    dests = map |> Map.values() |> Enum.map(&List.wrap/1) |> List.flatten()
    %{destination_count: length(dests), row_count: row_count, depth: max_depth, result: :ok}
  end

  defp stop_meta({:error, _}, _row_count, max_depth),
    do: %{destination_count: 0, row_count: 0, depth: max_depth, result: :error}
end
