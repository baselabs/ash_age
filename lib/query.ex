# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Query do
  @moduledoc """
  Query structure for AGE graph queries.
  """

  alias AshAge.DataLayer.Info

  defstruct [
    :resource,
    :graph,
    :label,
    :repo,
    :timeout,
    :tenant,
    :tenant_value,
    :expression,
    :limit,
    :offset,
    filters: [],
    sort: [],
    params: %{},
    aggregates: []
  ]

  @type t :: %__MODULE__{
          resource: module(),
          graph: atom() | String.t(),
          label: atom() | String.t(),
          repo: module(),
          timeout: timeout() | nil,
          tenant: term() | nil,
          tenant_value: term() | nil,
          expression: Ash.Filter.t() | nil,
          limit: non_neg_integer() | nil,
          offset: non_neg_integer() | nil,
          filters: [String.t()],
          sort: [{atom(), Ash.Sort.sort_order()}],
          params: map(),
          aggregates: [Ash.Query.Aggregate.t()]
        }

  @doc """
  Converts a query to Cypher with parameters.

  Returns `{cypher_string, params_map}`.
  """
  @spec to_cypher(t()) :: {String.t(), map()}
  def to_cypher(%__MODULE__{} = query) do
    # Defense-in-depth: `label` feeds the cypher body and is only otherwise
    # validated at compile time — re-assert it here so a non-identifier can never
    # inject Cypher or break AGE dollar-quoting.
    label = AshAge.Migration.validate_identifier!(query.label)
    {where_parts, query} = build_where(query)

    parts =
      ["MATCH (n:#{label})"] ++
        build_where_clause(where_parts) ++
        ["RETURN n"] ++
        build_order_by(query) ++
        build_skip(query.offset) ++
        build_limit(query.limit)

    {Enum.join(parts, " "), query.params}
  end

  @doc """
  Builds the Cypher for a single aggregate over the query's filtered set.

  `MATCH (n:LABEL) WHERE <main filter> [AND <aggregate sub-filter>] RETURN <expr> AS agg`.
  Deliberately emits NO `LIMIT`/`SKIP`/`ORDER BY` even when the query carries them
  (the AshPostgres/ETS contract): an aggregate is computed over the FULL filtered
  set, not a page of it. The aggregate's own sub-query filter (its `query` field)
  is AND-ed into the WHERE so each aggregate narrows independently (one query is
  issued per aggregate by `run_aggregate_query/3`).
  """
  @spec aggregate_cypher(t(), Ash.Query.Aggregate.t(), atom() | String.t()) ::
          {String.t(), map()}
  def aggregate_cypher(query, aggregate, label) do
    label = AshAge.Migration.validate_identifier!(label)

    {main_parts, query} = build_where(query)
    {sub_parts, query} = sub_filter_clause(aggregate, query)
    where_parts = main_parts ++ sub_parts

    field = resolve_property(query, aggregate.field)
    expr = AshAge.Query.Aggregate.expr({aggregate.kind, field, uniq_opts(aggregate)})

    parts =
      ["MATCH (n:#{label})"] ++
        build_where_clause(where_parts) ++
        ["RETURN #{expr} AS agg"]

    {Enum.join(parts, " "), query.params}
  end

  # The aggregate's own sub-query filter → a WHERE fragment via the read-path
  # Filter translator. `aggregate.query` may be an Ash.Query (resolved), a keyword
  # list (resolved later by Ash — treated as no sub-filter here), or nil.
  defp sub_filter_clause(%Ash.Query.Aggregate{query: %Ash.Query{} = agg_query} = _agg, query) do
    case agg_query.filter do
      nil -> {[], query}
      filter -> translate_sub_filter(filter, query)
    end
  end

  defp sub_filter_clause(_agg, query), do: {[], query}

  defp translate_sub_filter(filter, query) do
    case AshAge.Query.Filter.translate(filter, query) do
      {:ok, query, ""} ->
        {[], query}

      {:ok, query, clause} ->
        {[clause], query}

      # Fail CLOSED: silently dropping an aggregate sub-filter would broaden the
      # set (a count meant to be narrowed) — a silent-correctness leak. The
      # UnsupportedFilter is structural (operator + field), value-free, so safe
      # to raise across the callback boundary (AGENTS.md rule 5).
      {:error, %AshAge.Errors.UnsupportedFilter{} = err} ->
        raise err
    end
  end

  defp uniq_opts(%Ash.Query.Aggregate{uniq?: true}), do: [uniq?: true]
  defp uniq_opts(_), do: []

  @doc """
  Builds the Cypher for a bulk destroy by query.

  Uses the read filter and applies sorting, offset, and limit before deletion.
  With `return_records?`, the same statement returns the deleted vertices.
  """
  @spec delete_cypher(t(), atom() | String.t(), boolean()) :: {String.t(), map()}
  def delete_cypher(query, label, return_records? \\ false) do
    label = AshAge.Migration.validate_identifier!(label)
    {where_parts, query} = build_where(query)

    base = ["MATCH (n:#{label})"] ++ build_where_clause(where_parts)

    modifiers = build_order_by(query) ++ build_skip(query.offset) ++ build_limit(query.limit)
    scope = if modifiers == [], do: base, else: base ++ ["WITH n" | modifiers]
    delete = if return_records?, do: ["DETACH DELETE n", "RETURN n"], else: ["DETACH DELETE n"]

    {Enum.join(scope ++ delete, " "), query.params}
  end

  @doc """
  Builds the bulk-update Cypher for `update_query/4`: applies one set of changes
  (plain attributes + translated atomics) to every record the query matches.

  Mirrors `delete_cypher/2`, replacing `DETACH DELETE n` with `SET <clauses> RETURN n`.
  Scoping source is `build_where(query)`. Ash's `:attribute` tenant predicate and
  bulk filters arrive through the data layer's `filter/3` callback (fail-closed
  into `query.filters`), NOT `query.expression` — that field carries only
  hand-built filters and is eagerly validated (`validate_expression`) before
  any query runs.
  LIMIT/SKIP honored via the same `WITH n` pass-through as destroy_query.
  `RETURN n` so updated records can be decoded when `return_records?` is set.
  """
  @spec update_cypher(t(), atom() | String.t(), String.t()) :: {String.t(), map()}
  def update_cypher(query, label, set_clauses_str) do
    label = AshAge.Migration.validate_identifier!(label)
    {where_parts, query} = build_where(query)

    base = ["MATCH (n:#{label})"] ++ build_where_clause(where_parts)

    body = update_slice(query) ++ ["SET #{set_clauses_str}", "RETURN n"]

    {Enum.join(base ++ body, " "), query.params}
  end

  @doc """
  Checks for duplicate primary keys on a label that has not installed its
  unique index. Groups the selected vertices by their original primary key
  before SET and returns a row when more than one vertex has that key.
  """
  @spec duplicate_pk_cypher(t(), atom() | String.t(), [atom()]) :: {String.t(), map()}
  def duplicate_pk_cypher(query, label, pk_fields) do
    label = AshAge.Migration.validate_identifier!(label)
    {where_parts, query} = build_where(query)

    pk_group =
      pk_fields
      |> Enum.with_index()
      |> Enum.map_join(", ", fn {f, i} ->
        "n.`#{resolve_property(query, f)}` AS pk#{i}"
      end)

    base = ["MATCH (n:#{label})"] ++ build_where_clause(where_parts)

    # Group the (sliced) set by every PK field; if any key matches >1 vertex → dup.
    check = ["WITH #{pk_group}, count(n) AS cnt WHERE cnt > 1 RETURN 1 LIMIT 1"]
    {Enum.join(base ++ update_slice(query) ++ check, " "), query.params}
  end

  defp update_slice(%{limit: nil, offset: nil}), do: []

  defp update_slice(query) do
    # The physical vertex ID breaks ties so the check and SET select the same rows.
    order =
      case build_order_by(query) do
        [] -> "ORDER BY id(n)"
        [order] -> order <> ", id(n)"
      end

    ["WITH n", order] ++ build_skip(query.offset) ++ build_limit(query.limit)
  end

  @doc """
  Adds a parameter to the query, returning the updated query and a `$paramN` reference.
  """
  @spec add_param(t(), term()) :: {t(), String.t()}
  def add_param(%__MODULE__{params: params} = query, value) do
    key = next_param_key(params, map_size(params) + 1)
    {%{query | params: Map.put(params, key, value)}, "$#{key}"}
  end

  # Returns the next free `paramN` key, skipping any already taken. A resource
  # attribute literally named `param<N>` shares this namespace with a filter/PK
  # scoping param, so `AshAge.DataLayer.reserve_attr_params/2` pre-seeds every
  # attribute name into `query.params` (in `filter/3` and `update_many_group`)
  # BEFORE any scoping-param allocation — this skip then never lands on an attr
  # name, and the SET attrs (`$<attr>`) stay disjoint from scoping (`$paramN`).
  # The per-record path pre-seeds `match_<pk>` + changed-attr keys in
  # `changeset_where`. The reservation seeds are dropped from WHERE params in
  # `run_update_query` so the real SET values win the merge.
  defp next_param_key(params, n) do
    key = "param#{n}"
    if Map.has_key?(params, key), do: next_param_key(params, n + 1), else: key
  end

  defp build_where(query) do
    filter_clauses = query.filters

    {expression_clauses, query} =
      if query.expression do
        case AshAge.Query.Filter.translate(query.expression, query) do
          {:ok, query, ""} -> {[], query}
          {:ok, query, clause} -> {[clause], query}
          _ -> {[], query}
        end
      else
        {[], query}
      end

    {filter_clauses ++ expression_clauses, query}
  end

  defp build_where_clause([]), do: []

  defp build_where_clause(parts) do
    ["WHERE " <> Enum.join(parts, " AND ")]
  end

  defp build_order_by(%{sort: []}), do: []

  defp build_order_by(query) do
    order =
      Enum.map_join(query.sort, ", ", fn {field, direction} ->
        sort_property("n.`#{resolve_property(query, field)}`", direction)
      end)

    ["ORDER BY " <> order]
  end

  # AGE's default null ordering agrees with PostgreSQL's. Explicit null ordering
  # uses a separate sort key so tied nulls fall through to the next field.
  defp sort_property(property, :asc), do: "#{property} ASC"
  defp sort_property(property, :desc), do: "#{property} DESC"

  defp sort_property(property, :asc_nils_first), do: null_order(property, 0, 1, "ASC")
  defp sort_property(property, :asc_nils_last), do: null_order(property, 1, 0, "ASC")
  defp sort_property(property, :desc_nils_first), do: null_order(property, 0, 1, "DESC")
  defp sort_property(property, :desc_nils_last), do: null_order(property, 1, 0, "DESC")

  defp null_order(property, null_rank, value_rank, direction) do
    "CASE WHEN #{property} IS NULL THEN #{null_rank} ELSE #{value_rank} END, " <>
      "#{property} #{direction}"
  end

  defp resolve_property(_query, nil), do: nil

  defp resolve_property(%{resource: nil}, field),
    do: AshAge.Migration.validate_identifier!(field)

  defp resolve_property(%{resource: resource}, field), do: Info.property(resource, field)

  defp build_skip(nil), do: []
  defp build_skip(offset) when is_integer(offset) and offset >= 0, do: ["SKIP #{offset}"]

  defp build_skip(offset) do
    raise ArgumentError, "invalid offset: #{inspect(offset)} (expected a non-negative integer)"
  end

  defp build_limit(nil), do: []
  defp build_limit(limit) when is_integer(limit) and limit >= 0, do: ["LIMIT #{limit}"]

  defp build_limit(limit) do
    raise ArgumentError, "invalid limit: #{inspect(limit)} (expected a non-negative integer)"
  end
end
