# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer do
  @moduledoc """
  Ash DataLayer for Apache AGE graph database.

  Stores Ash resources as vertices in an AGE graph within PostgreSQL.
  Uses the existing Ecto.Repo connection pool — no new database driver.
  All dynamic values use parameterized queries for safety.

  ## DSL

  ```elixir
  use Ash.Resource,
    data_layer: AshAge.DataLayer

  age do
    graph :my_graph
    repo MyApp.Repo
    label :MyLabel     # optional, defaults to the module's short name
    skip [:computed]   # optional, attributes excluded from AGE properties
    sensitive [:ssn]   # optional, classified attributes (binary-storage or skipped)
    rls_guc "myapp.tenant_id"  # optional, :attribute-only DB-enforced RLS backstop
    # tenant_graph {MyApp.Graphs, :for_tenant, []}  # optional, :context graph-name override

    edge :related_to do
      label :RELATES_TO
      direction :outgoing
      destination MyApp.OtherResource
    end
  end
  ```

  ## Capabilities

  Supports `:read`, `:create`, `:update`, `:destroy`, `:destroy_query`,
  `:bulk_create`, single and bulk `:upsert` (with PostgreSQL unique indexes),
  `:filter`
  (eq/not_eq/gt/lt/gte/lte/in/is_nil, boolean and nested expressions, and the
  case-sensitive string predicates contains/string_starts_with/
  string_ends_with over plain `:string` attributes), aggregates
  (count/sum/avg/min/max/exists over the resource's own records, with
  sub-filters), atomic updates (`Ash.Expr` translates to Cypher through
  `update_query/4`; distinct-changes batches through `update_many/3`),
  `:sort`, `:limit`, `:offset`, `:transact`, `:multitenancy` (`:attribute`
  and `:context`), `:composite_primary_key`, and `:changeset_filter`.

  Not supported (all fail closed with Ash build-time errors): lateral joins,
  relationship joins/paths in filters and aggregates (the bounded
  `AshAge.ManualRelationships.Traverse` manual relationship is the supported
  alternative), first/list/custom aggregate kinds, and aggregate sorting.

  Two subtleties: binary-storage attributes are **unsortable**
  (`can?({:sort, :binary})` is `false`) because the stored `$age64$`-tagged
  base64 form is not byte-order-preserving — sorting on one raises
  `Ash.Error.Query.UnsortableField` at query build; and range/sort/filter
  operations that cannot be pushed down faithfully are rejected rather than
  approximated (e.g. case-insensitive string predicates — openCypher has no
  case-insensitive form).

  ## Pagination

  Both Ash pagination strategies work: **offset** (`SKIP .. LIMIT ..`) and
  **keyset**. Keyset is supported *without* a native data-layer keyset
  capability — `can?(:keyset)` is intentionally not declared, so
  `Ash.Actions.Read.use_data_layer_keyset?/2` returns `false` and Ash takes
  its rewrite branch: it over-fetches by `limit + 1` and rewrites
  `page: [after: <keyset>]` into a compound sort + filter expression
  (`(rank > $x) OR (rank = $x AND id > $y)`, fully parameterized) built only
  from the comparison and boolean operators AshAge already supports. A keyset
  page filters with `WHERE` instead of walking and discarding the rows a deep
  `SKIP N` page skips. Binary-storage attributes are not keyset-sortable for the same
  reason they are not sortable (see above) — sort on a non-binary attribute.
  """

  @age %Spark.Dsl.Section{
    name: :age,
    describe: "Configuration for the AGE graph data layer",
    schema: [
      graph: [
        type: :atom,
        required: true,
        doc: "The AGE graph name (must be a valid identifier)"
      ],
      repo: [
        type: :atom,
        required: true,
        doc: "The Ecto.Repo module to use for database access"
      ],
      label: [
        type: {:or, [:atom, :string]},
        doc: "Vertex label in the graph. Defaults to the resource's short module name."
      ],
      skip: [
        type: {:list, :atom},
        default: [],
        doc: "List of attribute names to exclude from AGE vertex properties"
      ],
      sensitive: [
        type: {:list, :atom},
        default: [],
        doc:
          "Attribute names classified as sensitive. Fail-closed verifier check " <>
            "(AshAge.DataLayer.Verifiers.ValidateSensitive): each must be " <>
            "binary-storage-typed (app-side-encrypted bytes) or listed in `skip`. " <>
            "ash_age verifies the type SHAPE — encrypting is the host app's job. " <>
            "Verifier errors are compiler diagnostics; build with " <>
            "--warnings-as-errors to make them blocking."
      ],
      tenant_graph: [
        type: :mfa,
        doc:
          "MFA applied as `apply(m, f, [tenant | a])` returning the AGE graph name " <>
            "for a :context tenant. Defaults to a built-in collision-free encoder."
      ],
      rls_guc: [
        type: :string,
        doc:
          "Opt into DB-enforced RLS: the PostgreSQL custom GUC (e.g. \"ash_age.tenant_id\") " <>
            "ash_age sets per read/write so RLS policies scope by tenant. `:attribute` only."
      ]
    ],
    entities: [
      %Spark.Dsl.Entity{
        name: :edge,
        describe: "Defines an edge mapping from this vertex to another",
        args: [:name],
        target: AshAge.Edge,
        schema: [
          name: [
            type: :atom,
            required: true,
            doc: "Relationship name (must match an Ash relationship)"
          ],
          label: [
            type: :atom,
            required: true,
            doc: "Edge label in the graph (e.g., :RELATES_TO)"
          ],
          direction: [
            type: {:one_of, [:outgoing, :incoming, :both]},
            default: :outgoing,
            doc: "Edge direction"
          ],
          destination: [
            type: :atom,
            required: true,
            doc: "Destination resource module"
          ],
          properties: [
            type: {:list, :atom},
            default: [],
            doc: "Optional edge property keys, set from same-named action arguments."
          ]
        ]
      }
    ]
  }

  @behaviour Ash.DataLayer

  alias Ash.Actions.Helpers
  alias Ash.Actions.Helpers.Bulk, as: BulkHelpers
  alias Ash.Error.Changes.{InvalidAttribute, InvalidChanges, StaleRecord}
  alias Ash.Error.Invalid.TenantRequired
  alias Ash.Error.Query.InvalidFilterValue
  alias Ash.Error.Unknown.UnknownError
  alias AshAge.Cypher.Expr
  alias AshAge.Cypher.Parameterized
  alias AshAge.DataLayer.Info
  alias AshAge.Errors.{CreateFailed, QueryFailed, UnsupportedFilter, UpdateFailed}
  alias AshAge.Identity
  alias AshAge.Migration
  alias AshAge.Query.Filter
  alias AshAge.Telemetry
  alias AshAge.Type.{Agtype, Cast}
  alias Ecto.Adapters.SQL
  alias Ecto.Schema.Metadata

  @driver_errors [
    DBConnection.ConnectionError,
    DBConnection.OwnershipError,
    DBConnection.TransactionError,
    Postgrex.Error
  ]

  @constraint_messages %{
    check_violation: "violates a database check constraint",
    exclusion_violation: "conflicts with an existing record",
    foreign_key_violation: "violates a database reference constraint",
    not_null_violation: "requires a value",
    restrict_violation: "violates a database reference constraint",
    unique_violation: "conflicts with an existing record"
  }

  @input_codes [
    :character_not_in_repertoire,
    :invalid_binary_representation,
    :invalid_datetime_format,
    :invalid_text_representation,
    :numeric_value_out_of_range,
    :string_data_right_truncation,
    :untranslatable_character
  ]

  use Spark.Dsl.Extension,
    sections: [@age],
    transformers: [
      AshAge.DataLayer.Transformers.ValidateGraph,
      AshAge.DataLayer.Transformers.EnsureLabelled,
      AshAge.DataLayer.Transformers.ValidateLabelFormat,
      AshAge.DataLayer.Transformers.PersistAttributes
    ],
    verifiers: [
      AshAge.DataLayer.Verifiers.ValidateMultitenancyAttr,
      AshAge.DataLayer.Verifiers.ValidateEdge,
      AshAge.DataLayer.Verifiers.ValidateSensitive,
      AshAge.DataLayer.Verifiers.ValidateSkip
    ]

  # === Capability Declarations ===

  @impl true
  def can?(_, :read), do: true
  def can?(_, :create), do: true
  def can?(_, :update), do: true
  def can?(_, :destroy), do: true
  def can?(_, :transact), do: true
  def can?(_, :filter), do: true
  def can?(_, :limit), do: true
  def can?(_, :offset), do: true
  def can?(_, :boolean_filter), do: true
  def can?(_, :nested_expressions), do: true
  def can?(_, :sort), do: true
  # Ash asks {:sort, Ash.Type.storage_type(type)} (deps/ash sort.ex): binary
  # storage is stored as tagged base64, which is not byte-order-preserving, so
  # sorting it would return a silently wrong order. Rejecting here surfaces
  # Ash.Error.Query.UnsortableField at query build.
  def can?(_, {:sort, :binary}), do: false
  def can?(_, {:sort, _}), do: true
  # Operator support is advertised via {:filter_expr, struct} below — Ash core
  # never queries {:filter_operator, _} (verified against ash 3.33 and 3.36),
  # so the historical filter_operator clauses were vestigial and are removed.
  def can?(_, {:filter_expr, %Ash.Query.Operator.Eq{}}), do: true
  def can?(_, {:filter_expr, %Ash.Query.Operator.NotEq{}}), do: true
  def can?(_, {:filter_expr, %Ash.Query.Operator.In{}}), do: true
  def can?(_, {:filter_expr, %Ash.Query.Operator.IsNil{}}), do: true
  def can?(_, {:filter_expr, %Ash.Query.Operator.GreaterThan{}}), do: true
  def can?(_, {:filter_expr, %Ash.Query.Operator.LessThan{}}), do: true
  def can?(_, {:filter_expr, %Ash.Query.Operator.GreaterThanOrEqual{}}), do: true
  def can?(_, {:filter_expr, %Ash.Query.Operator.LessThanOrEqual{}}), do: true
  def can?(_, {:filter_expr, %Ash.Query.BooleanExpression{}}), do: true
  def can?(_, {:filter_expr, %Ash.Query.Not{}}), do: true

  # String predicates (case-sensitive forms; :ci_string attributes and CiString
  # values fail closed in Filter.translate — Cypher CONTAINS cannot express
  # case-insensitive matching).
  def can?(_, {:filter_expr, %Ash.Query.Function.Contains{}}), do: true
  def can?(_, {:filter_expr, %Ash.Query.Function.StringStartsWith{}}), do: true
  def can?(_, {:filter_expr, %Ash.Query.Function.StringEndsWith{}}), do: true
  def can?(_, {:filter_expr, _}), do: false
  def can?(_, :action_select), do: true
  def can?(_, :upsert), do: true
  def can?(_, :bulk_create), do: true
  def can?(_, :bulk_upsert_return_skipped), do: true
  def can?(_, :destroy_query), do: true
  def can?(_, {:lateral_join, _}), do: false
  # Aggregates: count/sum/avg/min/max/exists over the resource's own
  # records (no relationship path). A no-path aggregate is `is_unrelated?` in Ash
  # (`query.ex:3507-3510`), which requires BOTH `{:aggregate, kind}` AND
  # `{:aggregate, :unrelated}` — declaring only the former rejects every aggregate
  # at `Ash.Query` build (AggregatesNotSupported). `{:query_aggregate, kind}` gates
  # `Ash.aggregate/3` and countable pagination (`aggregate.ex:215`,
  # `set_primary_actions.ex:148`) — delegate to the kind whitelist.
  def can?(_, {:aggregate, kind})
      when kind in [:count, :sum, :avg, :min, :max, :exists],
      do: true

  def can?(_, {:aggregate, :unrelated}), do: true
  def can?(resource, {:query_aggregate, kind}), do: can?(resource, {:aggregate, kind})
  def can?(_, :aggregate_filter), do: true
  # first/list/custom/relationship-pathed aggregates are not supported (AGE has no
  # documented list aggregate; relationship aggregates compose Traverse — follow-on).
  def can?(_, {:aggregate, _}), do: false
  def can?(_, :multitenancy), do: true
  def can?(_, :composite_primary_key), do: true
  def can?(_, :changeset_filter), do: true
  # AGE Cypher cannot raise a structured Ash error from a query expression.
  def can?(_, :expr_error), do: false
  def can?(_, :update_query), do: true
  # update_many/3: distinct changes per record in one bulk call. Ash pre-groups
  # the batch by `{changeset.atomics, changeset.filter}` and dispatches each
  # group here (update_many.ex:130-178). We re-group defensively and synthesize
  # a per-group query carrying the group's filter + tenant discriminator + PK
  # scope, then delegate to the update_query machinery. Added in 2.0.0.
  def can?(_, :update_many), do: true
  def can?(_, {:atomic, :update}), do: true
  # Atomic expressions are supported for updates.
  def can?(_, _), do: false

  # === Required Callbacks ===

  @impl true
  def resource_to_query(resource, _domain) do
    graph = Info.graph(resource)
    label = Info.label(resource)
    execution = Info.execution(resource)

    %AshAge.Query{
      resource: resource,
      graph: graph,
      label: label,
      repo: execution.repo,
      timeout: execution.timeout
    }
  end

  @impl true
  def set_tenant(resource, %AshAge.Query{} = query, tenant) do
    # Fires only for :context (Ash guards `set_tenant` with the strategy). The
    # resolved name is validated by AshAge.Multitenancy.graph_name/2 and
    # re-validated at build time by Cypher.Parameterized (defense-in-depth).
    {:ok, %{query | graph: AshAge.Multitenancy.graph_name(resource, tenant)}}
  end

  @impl true
  def set_context(resource, %AshAge.Query{} = query, context) do
    # Captures the raw query tenant for RLS on reads, for every multitenancy
    # strategy (set_tenant/3 does not fire for :attribute). It changes nothing
    # unless the resource declares rls_guc. A custom `Ash.ToTenant` or
    # `parse_attribute` that changes the tenant's string form makes the read GUC
    # differ from the stored property, so RLS returns no rows rather than leaking.
    execution = Info.execution(resource, context)

    {:ok,
     %{
       query
       | repo: execution.repo,
         timeout: execution.timeout,
         tenant: context[:private][:tenant]
     }}
  end

  @impl true
  def run_query(%AshAge.Query{} = query, resource) do
    case validate_expression(query) do
      {:error, _} = e -> rejected_span(:read, resource, e)
      :ok -> do_run_query(query, resource)
    end
  end

  defp do_run_query(query, resource) do
    Telemetry.span(:read, %{resource: resource, multitenancy: strategy(resource)}, fn ->
      result =
        with_rls(resource, query.tenant, query, fn -> run_query_body(query, resource) end)
        |> unwrap_rls(resource)

      {result,
       %{
         row_count: row_count(result),
         result: Telemetry.result_tag(result),
         rls?: rls?(resource)
       }}
    end)
  end

  defp run_query_body(%AshAge.Query{} = query, resource) do
    {cypher, params} = AshAge.Query.to_cypher(query)

    result =
      if map_size(params) > 0 do
        build_and_query(query, query.graph, cypher, params, :read)
      else
        # static build has no params — nothing to encode, no rescue needed
        {sql, pg_params} = Parameterized.build_static(query.graph, cypher)
        execute_query(query, sql, pg_params, :read)
      end

    case result do
      {:ok, %{rows: rows}} ->
        property_map = Info.property_map(resource)
        attribute_types = Info.attribute_types(resource)

        records =
          Enum.map(rows, fn [agtype_text] ->
            vertex = Agtype.decode(agtype_text)

            attrs =
              Cast.vertex_to_resource_attrs(vertex, property_map, attribute_types)

            struct(resource, attrs)
          end)

        {:ok, records}

      {:error, _} = error ->
        error
    end
  end

  # === Aggregate Callbacks ===

  @impl true
  def add_aggregate(query, aggregate, _resource) do
    {:ok, %{query | aggregates: query.aggregates ++ [aggregate]}}
  end

  @impl true
  def add_aggregates(query, aggregates, resource) do
    # add_aggregate/3 always returns {:ok, _} (it appends and never fails), so the
    # reduce threads {:ok, query} straight through. (A `case … err -> {:halt, err}`
    # clause here would be unreachable — dialyzer pattern_match_cov.)
    Enum.reduce(aggregates, {:ok, query}, fn agg, {:ok, q} ->
      add_aggregate(q, agg, resource)
    end)
  end

  @impl true
  def run_aggregate_query(query, aggregates, resource) do
    case validate_expression(query) do
      {:error, _} = e -> rejected_span(:aggregate, resource, e)
      :ok -> do_run_aggregate_query(query, aggregates, resource)
    end
  end

  defp do_run_aggregate_query(query, aggregates, resource) do
    Telemetry.span(:aggregate, %{resource: resource, multitenancy: strategy(resource)}, fn ->
      result =
        with_rls(resource, query.tenant, query, fn ->
          run_aggregate_query_body(query, aggregates, resource)
        end)
        |> unwrap_rls(resource)

      {result,
       %{
         aggregate_count: length(aggregates),
         result: Telemetry.result_tag(result),
         rls?: rls?(resource)
       }}
    end)
  end

  defp run_aggregate_query_body(query, aggregates, resource) do
    # One Cypher per aggregate. AGE Cypher has no per-aggregate FILTER clause, so
    # aggregates with distinct sub-filters cannot share one MATCH...RETURN. Each
    # aggregate narrows independently; the cost is N round-trips for N aggregates
    # (rarely more than a few).
    Enum.reduce_while(aggregates, {:ok, %{}}, fn agg, {:ok, acc} ->
      case run_one_aggregate(query, agg, resource) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, agg.name, value)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp run_one_aggregate(query, agg, resource) do
    label = validated_label(resource)

    # A binary-storage field is stored as `$age64$` base64, which is
    # NOT byte-order-preserving. min/max over it would return the
    # lexicographically-extreme base64 string (silently wrong + a type mismatch);
    # sum/avg are nonsensical on ciphertext. Reject as UnsupportedFilter — the
    # same guard `Filter.rangeable/2` applies to the filter path (filter.ex:214).
    with :ok <- aggregate_field_rangeable?(resource, agg) do
      {cypher, params} = AshAge.Query.aggregate_cypher(query, agg, label)

      case build_and_query(query, query.graph, cypher, params, :read, agg: :agtype) do
        {:ok, %{rows: [[val_text]]}} ->
          {:ok, decode_aggregate(agg, Agtype.decode(val_text), resource)}

        # count/exists over an empty set still return [[0]] in AGE; this guard is
        # for the should-not-happen no-row case. Return the kind's zero value.
        {:ok, %{rows: []}} ->
          {:ok, AshAge.Query.Aggregate.decode_value(agg.kind, 0)}

        {:error, _} = error ->
          error
      end
    end
  end

  defp decode_aggregate(%{kind: kind, field: field}, value, resource)
       when kind in [:min, :max] do
    Cast.coerce_value(value, Map.fetch!(Info.attribute_types(resource), field))
  end

  defp decode_aggregate(%{kind: kind}, value, _resource),
    do: AshAge.Query.Aggregate.decode_value(kind, value)

  # Only the field-bearing comparison/arithmetic aggregates can hit the binary
  # hole. count/exists take no field (they count vertices), so they are always OK.
  defp aggregate_field_rangeable?(_resource, %Ash.Query.Aggregate{kind: kind})
       when kind in [:count, :exists],
       do: :ok

  defp aggregate_field_rangeable?(resource, %Ash.Query.Aggregate{kind: kind, field: field})
       when kind in [:min, :max, :sum, :avg] do
    attr = Ash.Resource.Info.attribute(resource, field)
    type = if attr, do: attr.type, else: nil
    constraints = if attr && is_list(attr.constraints), do: attr.constraints, else: []

    if Cast.binary_storage?(type, constraints) do
      {:error, UnsupportedFilter.exception(operator: kind, field: field)}
    else
      :ok
    end
  end

  defp aggregate_field_rangeable?(_resource, _agg), do: :ok

  # === CRUD Callbacks ===

  @impl true
  def create(resource, changeset) do
    Telemetry.span(:create, %{resource: resource, multitenancy: strategy(resource)}, fn ->
      result =
        with_changeset_rls(resource, changeset, fn execution ->
          do_create(resource, changeset, execution)
        end)

      {result,
       %{tenant?: tenant?(changeset), result: Telemetry.result_tag(result), rls?: rls?(resource)}}
    end)
  end

  defp do_create(resource, changeset, execution) do
    case write_graph(resource, changeset) do
      {:ok, graph} ->
        label = validated_label(resource)

        props = changeset_to_properties(resource, changeset)

        create_vertex(resource, execution, label, graph, props)

      {:error, :tenant_required} ->
        {:error, TenantRequired.exception(resource: resource)}
    end
  end

  defp create_vertex(resource, execution, label, graph, props) do
    cypher = create_cypher(label, props)

    with {:ok, {sql, bindings}} <- prepare_write(resource, graph, cypher, props, props) do
      execute_vertex_create(resource, execution, sql, bindings)
    end
  end

  defp create_cypher(label, props) do
    create = vertex_pattern(label, Map.keys(props), &"$#{&1}")
    "CREATE #{create} RETURN n"
  end

  # Include properties in the initial insertion. A blank vertex could violate
  # a unique index before its properties were set.
  defp vertex_pattern(label, [], _expression), do: "(n:#{label})"

  defp vertex_pattern(label, keys, expression) do
    properties =
      Enum.map_join(keys, ", ", fn key ->
        key = Migration.validate_identifier!(key)
        "`#{key}`: #{expression.(key)}"
      end)

    "(n:#{label} {#{properties}})"
  end

  defp execute_vertex_create(resource, repo, sql, bindings, arbiter \\ nil) do
    kind = if arbiter, do: {:upsert, resource, arbiter}, else: {:write, resource}
    opts = if arbiter, do: [mode: :savepoint], else: []

    case execute_query(repo, sql, bindings, kind, opts) do
      {:ok, %{rows: [[_]] = rows}} ->
        {:ok, hd(decode_records(resource, rows))}

      {:ok, _} ->
        {:error,
         CreateFailed.exception(resource: resource, reason: "expected one created vertex")}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Bulk-creates a batch of changesets via key-set-grouped `UNWIND ... CREATE`.

  A batch is fanned into one `SQL.query` per key-set group, so atomicity depends
  on Ash wrapping the batch in a transaction: on the default `transaction: :batch`
  path (this layer advertises `can?(:transact)`), a later-group failure rolls back
  earlier groups; under `transaction: false` the groups run unwrapped and a partial
  write is possible — the same contract single-create and AshPostgres carry.
  """
  @impl true
  def bulk_create(resource, changesets, opts) do
    # Ash passes a stream of %Ash.Changeset{} already carrying `.to_tenant` and a
    # `context.bulk_create.{index, ref}` stamp. Materialize preserving order, and
    # carry the changeset alongside its property map so returned records can be
    # tagged back to their originating changeset (Ash maps records to changesets
    # by `__metadata__.bulk_create_index`, NOT by positional order).
    entries = Enum.map(changesets, fn cs -> {cs, changeset_to_properties(resource, cs)} end)
    start = %{resource: resource, multitenancy: strategy(resource)}

    Telemetry.span(:bulk_create, start, fn ->
      result = run_bulk_create(resource, entries, opts)

      {result,
       %{
         batch_size: length(entries),
         group_count: length(group_bulk_entries(entries)),
         tenant?: bulk_tenant?(entries),
         result: Telemetry.result_tag(result),
         rls?: rls?(resource)
       }}
    end)
  end

  # An empty batch (e.g. a fully filtered stream) writes nothing and touches no DB,
  # so it has nothing to scope: it bypasses with_rls and returns `:ok` rather than
  # the blank-tenant error. It is the only callback that skips with_rls.
  defp run_bulk_create(_resource, [], _opts), do: :ok

  # Non-empty batch: identical with_rls wrap shape as the other four callbacks.
  defp run_bulk_create(resource, [{first, _} | _] = entries, opts) do
    execution = Info.changeset_execution(resource, first)

    if Enum.all?(entries, fn {cs, _} -> Info.changeset_execution(resource, cs) == execution end) do
      with_rls(resource, bulk_tenant(entries), execution, fn ->
        bulk_create_body(resource, entries, opts, execution)
      end)
      |> unwrap_rls(resource)
    else
      {:error,
       CreateFailed.exception(resource: resource, reason: "bulk create requires one repo and timeout")}
    end
  end

  defp bulk_create_body(resource, entries, opts, execution) do
    case bulk_graph(resource, entries) do
      {:ok, graph} ->
        if same_write_graph?(resource, graph, entries) and same_rls_tenant?(resource, entries) do
          do_bulk_create(resource, graph, entries, opts, execution)
        else
          {:error,
           CreateFailed.exception(
             resource: resource,
             reason: "mixed-tenant batch must share one graph and row-level security scope"
           )}
        end

      {:error, :tenant_required} ->
        {:error, TenantRequired.exception(resource: resource)}
    end
  end

  defp bulk_tenant?([]), do: false
  defp bulk_tenant?([{changeset, _} | _]), do: tenant?(changeset)

  # The RLS GUC value for a NON-EMPTY bulk batch: Ash batches by tenant, so every
  # changeset shares one `to_tenant`; read it off the first. Only ever called on
  # the non-empty branch — bulk_create/3 short-circuits an empty batch past
  # with_rls entirely (nothing to scope) before this is ever reached.
  defp bulk_tenant([{changeset, _} | _]), do: Map.get(changeset, :to_tenant)

  defp same_rls_tenant?(_resource, []), do: true

  defp same_rls_tenant?(resource, entries) do
    tenant = bulk_tenant(entries)

    not rls?(resource) or
      Enum.all?(entries, fn {changeset, _} -> changeset.to_tenant == tenant end)
  end

  @impl true
  def update(resource, changeset) do
    Telemetry.span(:update, %{resource: resource, multitenancy: strategy(resource)}, fn ->
      result =
        with_changeset_rls(resource, changeset, fn execution ->
          do_update(resource, changeset, execution)
        end)

      {result,
       %{
         tenant?: tenant?(changeset),
         stale?: stale?(result),
         result: Telemetry.result_tag(result),
         rls?: rls?(resource)
       }}
    end)
  end

  defp do_update(resource, changeset, execution) do
    case write_graph(resource, changeset) do
      {:ok, graph} ->
        label = validated_label(resource)
        changed_attrs = changeset_to_properties(resource, changeset)
        update_vertex(resource, changeset, execution, label, graph, changed_attrs)

      {:error, :tenant_required} ->
        {:error, TenantRequired.exception(resource: resource)}
    end
  end

  defp update_vertex(resource, changeset, execution, label, graph, changed_attrs) do
    plain_set = set_clauses(changed_attrs)

    # Match on the resource's full primary key (composite or non-:id supported).
    # `changed_attrs` are reserved so a match param never clobbers a SET param.
    pk = pk_pairs(resource, changeset)
    {where_clause, match_params} = pk_match_clause(stored_pk_fields(resource, pk), changed_attrs)

    case changeset_where(changeset, where_clause, Map.merge(changed_attrs, match_params)) do
      {:ok, full_where, params} ->
        # Translate `changeset.atomics` (a keyword list of {attr, expr}) via the
        # Cypher translator, threading the in-flight param names as `taken` so
        # positional atomic params cannot collide with plain-attr params. Atomics
        # emit AFTER plain attributes: Cypher SET is last-wins, so for a same-attr
        # plain+atomic conflict the atomic wins (mirrors Ash's intent). An
        # untranslatable expression returns UpdateFailed.
        case atomic_set_clauses(resource, changeset, Map.keys(params)) do
          {:ok, atomic_clauses, atomic_params} ->
            set_str = combine_set_clauses(plain_set, atomic_clauses)

            emit_update_cypher(
              {resource, execution},
              graph,
              label,
              pk,
              full_where,
              set_str,
              Map.merge(params, atomic_params),
              changed_attrs
            )

          {:error, _} ->
            {:error,
             UpdateFailed.exception(
               resource: resource,
               reason: "unsupported atomic expression on update"
             )}
        end

      {:error, _} ->
        {:error,
         UpdateFailed.exception(
           resource: resource,
           reason: "unsupported scoping filter on update"
         )}
    end
  end

  defp emit_update_cypher({resource, execution}, graph, label, pk, where, set, params, changed_attrs) do
    write = if set == "", do: "", else: "SET #{set}"

    cypher = """
    MATCH (n:#{label})
    WHERE #{where}
    #{write}
    RETURN n
    """

    with {:ok, {sql, bindings}} <- prepare_write(resource, graph, cypher, params, changed_attrs) do
      decode_update_result(
        resource,
        redacted_filter(pk),
        execute_query(execution, sql, bindings, {:write, resource})
      )
    end
  end

  # Translate `changeset.atomics` (keyword list of {attr, expr}) into SET
  # clauses via AshAge.Cypher.Expr, threading `taken` (the param names already
  # in flight) so positional atomic params allocate collision-free names.
  # Returns `{:ok, clauses_list, params_map}` (clauses_list empty when no
  # atomics) or `{:error, UnsupportedExpression}` (fail-closed).
  defp atomic_set_clauses(_resource, %{atomics: []}, _taken), do: {:ok, [], %{}}

  defp atomic_set_clauses(resource, changeset, taken) do
    initial = %{taken: MapSet.new(taken), count: 0, params: %{}}
    types = Info.attribute_types(resource)

    result =
      Enum.reduce_while(changeset.atomics, {:ok, [], initial}, fn {attr, value},
                                                                  {:ok, clauses, acc} ->
        options = %{
          taken: acc.taken,
          count: acc.count,
          resource: resource,
          type: Map.fetch!(types, attr)
        }

        case Expr.translate(value, options) do
          {:ok, frag, expr_params} ->
            attr_str = Info.property(resource, attr)
            clause = "n.`#{attr_str}` = #{frag}"
            new_taken = Enum.reduce(Map.keys(expr_params), acc.taken, &MapSet.put(&2, &1))

            {:cont,
             {:ok, clauses ++ [clause],
              %{
                acc
                | taken: new_taken,
                  count: acc.count + map_size(expr_params),
                  params: Map.merge(acc.params, expr_params)
              }}}

          {:error, _} = err ->
            {:halt, err}
        end
      end)

    case result do
      {:ok, clauses, acc} -> {:ok, clauses, acc.params}
      err -> err
    end
  end

  # Atomic clauses follow plain assignments so an atomic change takes precedence.
  defp combine_set_clauses(plain, []), do: plain
  defp combine_set_clauses("", atomic_clauses), do: Enum.join(atomic_clauses, ", ")

  defp combine_set_clauses(plain, atomic_clauses),
    do: plain <> ", " <> Enum.join(atomic_clauses, ", ")

  @impl true
  def destroy(resource, changeset) do
    Telemetry.span(:destroy, %{resource: resource, multitenancy: strategy(resource)}, fn ->
      result =
        with_changeset_rls(resource, changeset, fn execution ->
          do_destroy(resource, changeset, execution)
        end)

      {result,
       %{
         tenant?: tenant?(changeset),
         stale?: stale?(result),
         result: Telemetry.result_tag(result),
         rls?: rls?(resource)
       }}
    end)
  end

  defp do_destroy(resource, changeset, execution) do
    case write_graph(resource, changeset) do
      {:ok, graph} ->
        label = validated_label(resource)

        pk = pk_pairs(resource, changeset)
        {where_clause, match_params} = pk_match_clause(stored_pk_fields(resource, pk), %{})

        case changeset_where(changeset, where_clause, match_params) do
          {:ok, full_where, params} ->
            # `RETURN n` makes AGE echo each deleted vertex so we can distinguish a
            # real deletion from a no-match. Without it, `DETACH DELETE n` returns
            # zero rows whether or not anything matched — which would silently
            # report success for a scoping-denied (cross-tenant) delete. An empty
            # result therefore fails CLOSED as StaleRecord, mirroring update/2.
            cypher = """
            MATCH (n:#{label})
            WHERE #{full_where}
            DETACH DELETE n
            RETURN n
            """

            decode_destroy_result(
              resource,
              redacted_filter(pk),
              build_and_query(execution, graph, cypher, params, :write, n: :agtype)
            )

          {:error, _} ->
            {:error,
             QueryFailed.exception(
               query: "AGE delete query",
               reason: "unsupported scoping filter on destroy"
             )}
        end

      {:error, :tenant_required} ->
        {:error, TenantRequired.exception(resource: resource)}
    end
  end

  @impl true
  def upsert(resource, changeset, identity_fields, identity) do
    Telemetry.span(:upsert, %{resource: resource, multitenancy: strategy(resource)}, fn ->
      result =
        with_changeset_rls(resource, changeset, fn execution ->
          do_upsert(resource, changeset, identity_fields, identity, execution)
        end)

      {result,
       %{
         tenant?: tenant?(changeset),
         stale?: stale?(result),
         result: Telemetry.result_tag(result),
         rls?: rls?(resource)
       }}
    end)
  end

  defp do_upsert(resource, changeset, fields, identity, execution) do
    label = validated_label(resource)
    entry = {changeset, changeset_to_properties(resource, changeset)}
    opts = %{upsert_keys: fields, identity: identity}

    with {:ok, graph} <- write_graph(resource, changeset),
         {:ok, prepared} <- prepare_upsert(resource, graph, label, entry, opts) do
      in_write_transaction(execution, fn ->
        run_upsert(execution, resource, changeset, prepared, 3)
      end)
    else
      {:error, :tenant_required} -> {:error, TenantRequired.exception(resource: resource)}
      {:error, _} = error -> error
    end
  end

  defp prepare_upsert(resource, graph, label, {changeset, props}, opts) do
    identity = opts[:identity]
    keys = if identity, do: Identity.keys(resource, identity), else: opts[:upsert_keys]
    keys = keys || Identity.keys(resource, nil)
    opts = Map.put(opts, :upsert_keys, keys)
    query = %AshAge.Query{resource: resource, graph: graph, label: label, params: props}

    with :ok <- validate_upsert(resource, changeset, keys),
         {:ok, identity_filter} <- upsert_filter(resource, identity),
         {:ok, conflict} <-
           upsert_conflict(query, changeset, keys, identity, identity_filter, props),
         {:ok, {update, params, update_props}} <-
           prepare_conflict_update(conflict, changeset, props, opts),
         {:ok, {insert, bindings}} <-
           prepare_write(
             resource,
             graph,
             create_cypher(label, props),
             params,
             Map.merge(props, update_props)
           ) do
      {:ok,
       %{
         insert: insert,
         match: conflict_statement(conflict),
         update: update,
         bindings: bindings,
         arbiter: Identity.index_name(resource, identity),
         graph: graph,
         label: label,
         tenant_scoped?: Ash.Resource.Info.multitenancy_attribute(resource) in keys,
         values: Map.get(conflict, :values),
         identity_filter: identity_filter
       }}
    end
  end

  defp validate_upsert(resource, %{atomics: [_ | _]}, _keys) do
    {:error,
     CreateFailed.exception(resource: resource, reason: "atomics are not supported on upsert")}
  end

  defp validate_upsert(resource, _changeset, keys) do
    skip = Info.skip(resource)

    if keys != [] and
         Enum.all?(keys, &(Ash.Resource.Info.attribute(resource, &1) && &1 not in skip)) do
      :ok
    else
      {:error,
       CreateFailed.exception(resource: resource, reason: "upsert keys must be stored attributes")}
    end
  end

  defp upsert_filter(resource, identity),
    do: normalize_upsert_filter(Identity.filter(resource, identity), resource)

  defp normalize_upsert_filter({:error, :requires_stored_attributes}, resource) do
    {:error,
     CreateFailed.exception(
       resource: resource,
       reason: "upsert filters must refer to stored attributes on the resource"
     )}
  end

  defp normalize_upsert_filter(result, _resource), do: result

  defp upsert_conflict(query, changeset, keys, identity, identity_filter, props) do
    values = Enum.map(keys, &{&1, Ash.Changeset.get_attribute(changeset, &1)})
    nils_distinct? = is_nil(identity) or identity.nils_distinct?
    filter = identity_filter || %Ash.Filter{}

    # A partial identity constrains both records. Evaluate the incoming predicate
    # with the same Cypher operators and null semantics used for the stored row.
    with {:ok, query, stored} <- Filter.translate(filter, query),
         {:ok, query, incoming} <- Filter.translate(filter, query, props) do
      if nils_distinct? and Enum.any?(values, &is_nil(elem(&1, 1))) do
        {:ok, %{query: query, match: nil}}
      else
        {:ok, upsert_match(query, [stored, incoming], values)}
      end
    end
  end

  defp upsert_match(query, predicates, values) do
    types = Info.attribute_types(query.resource)

    {clauses, query} =
      Enum.map_reduce(values, query, fn {field, value}, query ->
        field_name = Info.property(query.resource, field)

        if is_nil(value) do
          {"n.`#{field_name}` IS NULL", query}
        else
          {query, param} =
            AshAge.Query.add_param(query, Cast.serialize_value(value, Map.fetch!(types, field)))

          {"n.`#{field_name}` = #{param}", query}
        end
      end)

    where = (predicates ++ clauses) |> Enum.reject(&(&1 == "")) |> Enum.join(" AND ")
    match = "MATCH (n:#{query.label}) WHERE #{where}"
    %{query: query, match: match, values: values}
  end

  defp prepare_conflict_update(%{match: nil, query: query}, _changeset, _props, _opts) do
    {:ok, {nil, query.params, %{}}}
  end

  defp prepare_conflict_update(%{match: match, query: query}, changeset, props, opts) do
    props = upsert_update_properties(changeset, props, opts)
    {query, set} = upsert_set(query, props)
    incoming = struct(changeset.data, changeset.attributes)

    with {:ok, filter} <- upsert_condition(changeset, incoming),
         :ok <-
           normalize_upsert_filter(
             Identity.validate_filter(changeset.resource, filter),
             changeset.resource
           ),
         {:ok, query, condition} <- Filter.translate(filter, query) do
      where = if condition == "", do: "", else: " AND (#{condition})"
      sql = Parameterized.statement(query.graph, match <> where <> set <> " RETURN n", n: :agtype)
      {:ok, {sql, query.params, props}}
    end
  end

  defp upsert_condition(%{filter: nil}, _incoming), do: {:ok, %Ash.Filter{}}

  defp upsert_condition(changeset, incoming) do
    Ash.Filter.hydrate_refs(changeset.filter, %{
      resource: changeset.resource,
      conflicting_upsert_values: incoming
    })
  end

  defp upsert_update_properties(changeset, props, opts) do
    explicit = Map.keys(changeset.attributes) -- changeset.defaults

    fields =
      opts[:upsert_fields] || changeset.context[:private][:upsert_fields] ||
        explicit -- opts.upsert_keys

    properties = Info.attribute_map(changeset.resource)
    picked = Map.take(props, Map.values(Map.take(properties, fields)))

    if map_size(picked) > 0 and touch_upsert_defaults?(changeset, opts) do
      defaults =
        Ash.Changeset.set_defaults(%{changeset | attributes: %{}, defaults: []}, :update, true)

      excluded = Map.values(Map.take(properties, opts.upsert_keys))

      changeset.resource
      |> changeset_to_properties(defaults)
      |> Map.drop(excluded)
      |> Map.merge(picked, fn _key, default, incoming ->
        if is_nil(incoming), do: default, else: incoming
      end)
    else
      picked
    end
  end

  defp touch_upsert_defaults?(changeset, opts) do
    opts[:touch_update_defaults?] != false and
      changeset.context[:private][:touch_update_defaults?] != false and
      changeset.context[:data_layer][:touch_update_defaults?] != false
  end

  defp upsert_set(query, props) do
    {clauses, query} =
      Enum.map_reduce(props, query, fn {key, value}, query ->
        field = AshAge.Migration.validate_identifier!(key)

        if Map.fetch(query.params, key) === {:ok, value} do
          {"n.`#{field}` = $#{field}", query}
        else
          {query, param} = AshAge.Query.add_param(query, value)
          {"n.`#{field}` = #{param}", query}
        end
      end)

    set = if clauses == [], do: "", else: " SET " <> Enum.join(clauses, ", ")
    {query, set}
  end

  defp run_upsert(_repo, _resource, _changeset, _prepared, 0),
    do: {:error, serialization_failure()}

  defp run_upsert(repo, resource, changeset, prepared, attempts) do
    with {:ok, records} <- find_upsert_conflicts(repo, resource, prepared) do
      case records do
        [] -> insert_upsert(repo, resource, changeset, prepared, attempts)
        [{id, _record}] -> lock_upsert_conflict(repo, resource, changeset, prepared, id, attempts)
        _ -> duplicate_identity_error(resource)
      end
    end
  end

  defp insert_upsert(repo, resource, changeset, prepared, attempts) do
    case execute_vertex_create(
           resource,
           repo,
           prepared.insert,
           prepared.bindings,
           prepared.arbiter
         ) do
      {:error, :identity_conflict} ->
        recover_upsert(repo, resource, changeset, prepared, attempts)

      result ->
        result
    end
  end

  defp recover_upsert(repo, resource, changeset, prepared, attempts) do
    with {:ok, records} <- find_upsert_conflicts(repo, resource, prepared) do
      case records do
        [] -> retry_invisible_conflict(repo, resource, changeset, prepared, attempts)
        [{id, _record}] -> lock_upsert_conflict(repo, resource, changeset, prepared, id, attempts)
        _ -> duplicate_identity_error(resource)
      end
    end
  end

  defp retry_invisible_conflict(repo, resource, changeset, prepared, attempts) do
    # A unique index can see a committed row newer than a repeatable snapshot.
    # PostgreSQL's ON CONFLICT reports that case as a serialization failure.
    sql = """
    SELECT current_setting('transaction_isolation'),
           pg_catalog.row_security_active(to_regclass(format('%I.%I', $1::text, $2::text)))
    """

    case execute_query(repo, sql, [to_string(prepared.graph), prepared.label], :read) do
      {:ok, %{rows: [[level, rls?]]}}
      when level in ["repeatable read", "serializable"] and (not rls? or prepared.tenant_scoped?) ->
        {:error, serialization_failure()}

      {:ok, %{rows: [[_level, true]]}} ->
        {:error,
         StaleRecord.exception(resource: resource, filter: redacted_filter(prepared.values || []))}

      {:ok, _} ->
        run_upsert(repo, resource, changeset, prepared, attempts - 1)

      {:error, _} = error ->
        error
    end
  end

  defp lock_upsert_conflict(repo, resource, changeset, prepared, id, attempts) do
    graph = Migration.validate_identifier!(prepared.graph)
    label = Migration.validate_identifier!(prepared.label)

    sql =
      ~s|SELECT 1 FROM ONLY "#{graph}"."#{label}" | <>
        "WHERE id = $1::text::ag_catalog.graphid FOR UPDATE"

    case execute_query(repo, sql, [to_string(id)], :read) do
      {:ok, %{rows: [[1]]}} ->
        update_locked_conflict(repo, resource, changeset, prepared, id, attempts)

      {:ok, %{rows: []}} ->
        run_upsert(repo, resource, changeset, prepared, attempts - 1)

      {:error, _} = error ->
        error
    end
  end

  defp update_locked_conflict(repo, resource, changeset, prepared, id, attempts) do
    with {:ok, records} <- find_upsert_conflicts(repo, resource, prepared) do
      case records do
        [{^id, record}] -> update_upsert_conflict(repo, resource, changeset, prepared, record)
        _ when length(records) > 1 -> duplicate_identity_error(resource)
        _ -> run_upsert(repo, resource, changeset, prepared, attempts - 1)
      end
    end
  end

  defp duplicate_identity_error(resource) do
    {:error,
     CreateFailed.exception(
       resource: resource,
       reason: "upsert matched multiple vertices for one identity"
     )}
  end

  defp conflict_statement(%{match: nil}), do: nil

  defp conflict_statement(%{query: query, match: match}) do
    Parameterized.statement(query.graph, match <> " RETURN n LIMIT 2", n: :agtype)
  end

  defp find_upsert_conflicts(_repo, _resource, %{match: nil}), do: {:ok, []}

  defp find_upsert_conflicts(repo, resource, %{match: match, bindings: bindings}) do
    with {:ok, %{rows: rows}} <- execute_query(repo, match, bindings, :read) do
      {:ok,
       Enum.map(rows, fn [text] ->
         vertex = Agtype.decode(text)

         attrs =
           Cast.vertex_to_resource_attrs(
             vertex,
             Info.property_map(resource),
             Info.attribute_types(resource)
           )

         {vertex.id, struct(resource, attrs)}
       end)}
    end
  end

  defp update_upsert_conflict(repo, resource, changeset, prepared, conflict_record) do
    case execute_query(repo, prepared.update, prepared.bindings, {:write, resource}) do
      {:ok, %{rows: []}} ->
        {:ok, skipped_upsert(changeset, prepared, conflict_record)}

      result ->
        decode_update_result(resource, redacted_filter(prepared.values), result)
    end
  end

  defp skipped_upsert(changeset, prepared, record) do
    filters =
      Enum.map(prepared.values, fn
        {key, nil} -> {key, [is_nil: true]}
        pair -> pair
      end)

    tenant_filter = Helpers.upsert_tenant_filter(changeset) || []

    query =
      changeset.resource
      |> Ash.Query.do_filter(filters)
      |> Ash.Query.do_filter(prepared.identity_filter)
      |> Ash.Query.do_filter(tenant_filter)
      |> Ash.Query.set_tenant(changeset.tenant)

    callback = fn ->
      if Enum.all?(tenant_filter, fn {field, value} -> Map.fetch!(record, field) == value end) do
        {:ok, Ash.Resource.put_metadata(record, :upsert_skipped, true)}
      else
        {:error,
         StaleRecord.exception(
           resource: changeset.resource,
           filter: redacted_filter(prepared.values)
         )}
      end
    end

    {:upsert_skipped, query, callback}
  end

  @impl true
  def destroy_query(query, changeset, resource, opts) do
    query = put_changeset_execution(query, resource, changeset)

    case validate_expression(query) do
      {:error, _} = e -> rejected_span(:destroy, resource, e)
      :ok -> do_destroy_query(query, resource, opts)
    end
  end

  defp do_destroy_query(query, resource, opts) do
    Telemetry.span(:destroy, %{resource: resource, multitenancy: strategy(resource)}, fn ->
      result =
        with_rls(resource, query.tenant, query, fn ->
          destroy_query_body(query, resource, opts)
        end)
        |> unwrap_rls(resource)

      {result,
       %{
         tenant?: not is_nil(query.tenant),
         result: Telemetry.result_tag(result),
         rls?: rls?(resource)
       }}
    end)
  end

  defp destroy_query_body(query, resource, opts) do
    label = validated_label(resource)
    return_records? = Map.get(opts, :return_records?, false)
    {cypher, params} = AshAge.Query.delete_cypher(query, label, return_records?)

    case build_and_query(query, query.graph, cypher, params, :write, n: :agtype) do
      {:ok, %{rows: rows}} when return_records? -> {:ok, decode_records(resource, rows)}
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  # Ash adds the mutation and tenant filters to the query before dispatch.
  @impl true
  def update_query(query, changeset, resource, opts) do
    query = put_changeset_execution(query, resource, changeset)

    case validate_expression(query) do
      {:error, _} = e -> rejected_span(:update_query, resource, e)
      :ok -> do_update_query(query, changeset, resource, opts)
    end
  end

  defp put_changeset_execution(query, _resource, nil), do: query

  defp put_changeset_execution(query, resource, changeset) do
    execution = Info.changeset_execution(resource, changeset, query)
    %{query | repo: execution.repo, timeout: execution.timeout}
  end

  defp do_update_query(query, changeset, resource, opts) do
    Telemetry.span(:update_query, %{resource: resource, multitenancy: strategy(resource)}, fn ->
      result =
        with_rls(resource, query.tenant, query, fn ->
          update_query_body(query, changeset, resource, opts)
        end)
        |> unwrap_rls(resource)

      {result,
       %{
         tenant?: not is_nil(query.tenant),
         result: Telemetry.result_tag(result),
         rls?: rls?(resource),
         atomic?: changeset.atomics != []
       }}
    end)
  end

  @impl true
  def update_many(_resource, [], _opts), do: :ok

  def update_many(resource, [first | _] = changesets, opts) do
    Telemetry.span(:update_many, %{resource: resource, multitenancy: strategy(resource)}, fn ->
      tenant = opts[:tenant]
      execution = Info.changeset_execution(resource, first)
      result = run_update_many(resource, changesets, opts, tenant, execution)

      # `atomic?` is true when ANY changeset in the batch carried an expr-based
      # atomic (vs plain attribute sets). Value-free: a boolean over the change
      # shape, not a row value.
      batch_atomic? = Enum.any?(changesets, fn cs -> cs.atomics != [] end)

      {result,
       %{
         tenant?: not is_nil(tenant),
         result: Telemetry.result_tag(result),
         rls?: rls?(resource),
         atomic?: batch_atomic?
       }}
    end)
  end

  # Each group builds a query from its shared filter, tenant, and primary keys.
  defp run_update_many(resource, changesets, opts, tenant, execution) do
    if Enum.all?(changesets, &(Info.changeset_execution(resource, &1) == execution)) do
      with_rls(resource, tenant, execution, fn ->
        update_many_body(resource, changesets, Map.put(opts, :execution, execution), tenant)
      end)
      |> unwrap_rls(resource)
    else
      {:error,
       UpdateFailed.exception(resource: resource, reason: "bulk update requires one repo and timeout")}
    end
  end

  defp update_many_body(resource, changesets, opts, tenant) do
    label = validated_label(resource)

    # A missing tenant is allowed for global attribute-multitenant resources.
    if Ash.Resource.Info.multitenancy_strategy(resource) == :attribute and
         not Ash.Resource.Info.multitenancy_global?(resource) and
         tenant in [nil, ""] do
      {:error, TenantRequired.exception(resource: resource)}
    else
      update_many_grouped(resource, changesets, opts, tenant, label)
    end
  end

  defp update_many_grouped(resource, changesets, opts, tenant, label) do
    case update_many_graph(resource, tenant) do
      {:ok, graph} ->
        # Re-group defensively. Ash pre-groups by `{atomics, filter}`, but static
        # attribute values live in `changeset.attributes` (NOT `atomics`) — so two
        # inputs `{rec, %{count: 10}}` and `{rec, %{count: 20}}` share the same
        # atomics (empty) and would collapse into one group, letting the
        # representative's `%{count: 10}` SET apply to both. Including `attributes`
        # in the key splits them into uniform-SET sub-groups, each correct. The
        # atomics term is the shared EXPR (e.g. count+1) — grouped by structural
        # identity, so identical exprs still batch.
        groups =
          Enum.group_by(changesets, fn cs -> {cs.atomics, cs.filter, cs.attributes} end)

        run_update_many_groups(groups, resource, graph, label, tenant, opts)

      {:error, :tenant_required} ->
        # :context multitenancy with a nil/blank tenant: there is no global graph
        # to fall back to — fail CLOSED (no silent cross-tenant write).
        {:error, TenantRequired.exception(resource: resource)}
    end
  end

  defp run_update_many_groups(groups, resource, graph, label, tenant, opts) do
    Enum.reduce_while(groups, {:ok, []}, fn {_group_key, group_changesets}, {:ok, acc_records} ->
      case update_many_group(
             resource,
             graph,
             label,
             tenant,
             hd(group_changesets),
             group_changesets,
             opts
           ) do
        # `:ok` arises from run_update_query whenever `return_records?` is false
        # (Ash does not request records for this batch) — continue with no records.
        :ok -> {:cont, {:ok, acc_records}}
        {:ok, records} -> {:cont, {:ok, acc_records ++ records}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp update_many_group(resource, graph, label, tenant, representative, group_changesets, opts) do
    query = %AshAge.Query{
      resource: resource,
      graph: graph,
      label: label,
      repo: opts.execution.repo,
      timeout: opts.execution.timeout,
      tenant: tenant
    }

    # Reserve every attribute name before any scoping param allocation so a
    # PK/tenant/filter `$paramN` can never share a name with a SET attr (the
    # `param<N>`-collision class). Same discipline as `filter/3` on the
    # update_query path; covers update_many's synthesized query.
    query = reserve_attr_params(query, resource)

    # Translate the group's changeset.filter now and fail closed on an
    # untranslatable operator; `build_where` would drop it and widen the SET to
    # primary key and tenant. A no-op group (no atomics and no effective attrs)
    # runs a scoped read below and returns the matched records unchanged, so the
    # filter still gates the result.
    query = scope_to_filter(query, representative.filter)

    case query do
      {:error, _} = e ->
        e

      query ->
        # Scope the SET to (a) the tenant discriminator for :attribute resources
        # and (b) exactly this group's PKs — so a synthesized query can never
        # widen past the group Ash handed us.
        query = scope_to_tenant(query, resource, tenant)
        query = scope_to_group_pks(query, resource, group_changesets)

        update_query_body(query, representative, resource, opts)
    end
  end

  # Fail CLOSED on a duplicate-PK-in-graph anomaly: AGE enforces no PK
  # uniqueness, so a bulk update/read by PK can match 2+ physical rows for one
  # input PK. Deduping the RETURNED records would hide that the SET already wrote
  # every match (silent multi-row corruption for one logical update) — so detect
  # the cardinality violation and fail closed (the surrounding transaction rolls
  # the write back). Consistent with the single-record reroute's guard. Returns
  # `{:ok, records}` when every PK is distinct, `{:error, UpdateFailed}` otherwise.
  defp fail_closed_on_duplicate_pk(resource, records) do
    pk_fields = Ash.Resource.Info.primary_key(resource)
    counts = Enum.frequencies_by(records, &Map.take(&1, pk_fields))

    case Enum.find(counts, fn {_pk, n} -> n > 1 end) do
      nil ->
        {:ok, records}

      {_pk, n} ->
        {:error,
         UpdateFailed.exception(
           resource: resource,
           reason: "update_many matched #{n} rows for one primary key (duplicate rows in graph?)"
         )}
    end
  end

  # Single-record duplicate-PK error (Ash's per-record wrapper requires exactly 1).
  defp duplicate_pk_error(resource, n) do
    {:error,
     UpdateFailed.exception(
       resource: resource,
       reason: "update matched #{n} rows for one primary key (duplicate rows in graph?)"
     )}
  end

  # Bulk-path result: fail-closed on duplicate-PK, else return records (or :ok).
  defp bulk_update_result(resource, decoded, return_records?) do
    case fail_closed_on_duplicate_pk(resource, decoded) do
      {:ok, decoded} when return_records? -> {:ok, decoded}
      {:ok, _} -> :ok
      {:error, _} = e -> e
    end
  end

  # Rejects a query whose `expression` does not translate, so
  # `Query.build_where` never drops it and broadens the query.
  defp validate_expression(%AshAge.Query{expression: nil}), do: :ok

  defp validate_expression(%AshAge.Query{} = query) do
    case AshAge.Query.Filter.translate(query.expression, query) do
      {:ok, _, _} -> :ok
      {:error, _} = e -> e
    end
  end

  # A build-rejected expression still emits its operation span (the docs'
  # "every operation" promise), surfacing as :stop with result: :error —
  # value-free, like every span.
  defp rejected_span(op, resource, error) do
    Telemetry.span(op, %{resource: resource, multitenancy: strategy(resource)}, fn ->
      # rls? is FALSE: rejection happens BEFORE with_rls — no GUC transaction ran.
      {error, %{result: Telemetry.result_tag(error), rls?: false}}
    end)
  end

  # Translates a changeset.filter into a WHERE clause on `query.filters` (not
  # `query.expression`, which `build_where` drops when untranslatable), failing
  # closed. A nil filter adds no clause.
  defp scope_to_filter(query, nil), do: query

  defp scope_to_filter(query, %Ash.Filter{expression: nil}), do: query

  defp scope_to_filter(query, %Ash.Filter{} = filter) do
    case Filter.translate(filter, query) do
      {:ok, query, ""} ->
        query

      {:ok, query, clause} ->
        %{query | filters: query.filters ++ [clause]}

      {:error, _} = e ->
        e
    end
  end

  # :context → per-tenant graph (fail-closed on blank tenant). :attribute / none
  # → the resource's base graphs (the tenant discriminator is a WHERE predicate,
  # not a graph choice).
  defp update_many_graph(resource, tenant) do
    if Ash.Resource.Info.multitenancy_strategy(resource) == :context do
      case tenant do
        blank when blank in [nil, ""] -> {:error, :tenant_required}
        t -> {:ok, AshAge.Multitenancy.graph_name(resource, t)}
      end
    else
      {:ok, Info.graph(resource)}
    end
  end

  # Adds the `:attribute` tenant discriminator to the WHERE (n.`attr` = $tenant).
  # For :attribute resources, Ash's handle_attribute_multitenancy normally adds
  # this BEFORE the data layer — but update_many bypasses that step (no query
  # goes through Ash's read path), so we build it here from opts[:tenant]. The
  # value is run through the resource's multitenancy_parse_attribute, matching
  # Ash's own handling (read.ex:2749-2755). No-op for :context (graph isolation)
  # and for non-multitenant resources.
  defp scope_to_tenant(query, resource, tenant) do
    strategy = Ash.Resource.Info.multitenancy_strategy(resource)

    # Ash treats an empty string as a supplied tenant and scopes to it.
    if strategy == :attribute and tenant != nil do
      attr = Ash.Resource.Info.multitenancy_attribute(resource)

      if attr do
        {m, f, a} = Ash.Resource.Info.multitenancy_parse_attribute(resource)
        parsed = apply(m, f, [tenant | a])
        {query, param} = AshAge.Query.add_param(query, parsed)
        key = Info.property(resource, attr)
        %{query | filters: query.filters ++ ["n.`#{key}` = #{param}"]}
      else
        query
      end
    else
      query
    end
  end

  # Bounds the SET to exactly this group's PKs.
  # Single-attr PK → `n.`pk` IN $pks` (one list param, AGE binds JSON list).
  # Composite PK → OR-disjunction of per-record AND-conjunctions (AGE has no
  # row-valued IN). PK values are serialized by attribute type so equality matches
  # the stored wire form (binary-tagged, date-ISO — same as the filter path).
  defp scope_to_group_pks(query, resource, group_changesets) do
    pk_fields = Ash.Resource.Info.primary_key(resource)
    types = Info.attribute_types(resource)

    if length(pk_fields) == 1 do
      [pk] = pk_fields
      type = Map.get(types, pk)
      values = Enum.map(group_changesets, &Cast.serialize_value(pk_value(&1, pk), type))
      {query, param} = AshAge.Query.add_param(query, values)
      key = Info.property(resource, pk)
      %{query | filters: query.filters ++ ["n.`#{key}` IN #{param}"]}
    else
      {disjuncts, query} =
        Enum.map_reduce(
          group_changesets,
          query,
          &composite_pk_conjuncts(&1, &2, pk_fields, types)
        )

      %{query | filters: query.filters ++ ["(" <> Enum.join(disjuncts, " OR ") <> ")"]}
    end
  end

  # One record's composite-PK match as an AND-conjunction, threading param
  # allocation. `(n.`k1` = $p1 AND n.`k2` = $p2)`. Extracted from
  # scope_to_group_pks to keep nesting under credo's max.
  defp composite_pk_conjuncts(changeset, query, pk_fields, types) do
    {conjuncts, query} =
      Enum.map_reduce(pk_fields, query, fn field, q2 ->
        type = Map.get(types, field)

        {q2, param} =
          AshAge.Query.add_param(q2, Cast.serialize_value(pk_value(changeset, field), type))

        key = Info.property(query.resource, field)
        {"n.`#{key}` = #{param}", q2}
      end)

    {"(" <> Enum.join(conjuncts, " AND ") <> ")", query}
  end

  defp pk_value(changeset, field), do: Ash.Changeset.get_data(changeset, field)

  defp update_query_body(query, changeset, resource, opts) do
    label = validated_label(resource)
    return_records? = Map.get(opts, :return_records?, false)

    changed_attrs = changeset_to_properties(resource, changeset)
    plain_set = set_clauses(changed_attrs)

    # Translate atomics, threading the in-flight param names (plain attrs + the
    # WHERE params from build_where) so positional atomic params can't collide.
    taken = Map.keys(changed_attrs) ++ Map.keys(query.params)

    case atomic_set_clauses(resource, changeset, taken) do
      {:ok, [], _atomic_params} when plain_set == "" ->
        noop_update_query(query, changeset, resource, return_records?)

      {:ok, atomic_clauses, atomic_params} ->
        set_str = combine_set_clauses(plain_set, atomic_clauses)

        run_update_query(
          query,
          label,
          set_str,
          changed_attrs,
          atomic_params,
          resource,
          return_records?,
          changeset
        )

      {:error, _} ->
        {:error,
         UpdateFailed.exception(
           resource: resource,
           reason: "unsupported atomic expression in bulk update"
         )}
    end
  end

  defp noop_update_query(_query, _changeset, _resource, false), do: :ok

  defp noop_update_query(query, changeset, resource, true) do
    with {:ok, records} <- run_query_body(query, resource) do
      update_query_result(resource, changeset, records, true, [])
    end
  end

  defp run_update_query(
         query,
         label,
         set_str,
         changed_attrs,
         atomic_params,
         resource,
         return_records?,
         changeset
       ) do
    with :ok <- verify_bulk_update_keys(query, label, resource) do
      run_update_set(
        query,
        label,
        set_str,
        changed_attrs,
        atomic_params,
        resource,
        return_records?,
        changeset
      )
    end
  end

  defp verify_bulk_update_keys(query, label, resource) do
    sql = """
    SELECT EXISTS (
      SELECT 1 FROM pg_catalog.pg_index
      WHERE indexrelid = to_regclass(format('%I.%I', $1::text, $2::text))
        AND indrelid = to_regclass(format('%I.%I', $1::text, $3::text))
        AND indisunique AND indisvalid AND indpred IS NULL
    )
    """

    args = [to_string(query.graph), Identity.index_name(resource, nil), label]

    case execute_query(query, sql, args, :read) do
      {:ok, %{rows: [[true]]}} ->
        :ok

      {:ok, %{rows: [[false]]}} ->
        precheck_no_duplicate_pk(query, label, Identity.keys(resource, nil), resource)

      {:error, _} = error ->
        error
    end
  end

  defp precheck_no_duplicate_pk(query, label, pk_fields, resource) do
    {check_cypher, check_params} = AshAge.Query.duplicate_pk_cypher(query, label, pk_fields)

    case build_and_query(query, query.graph, check_cypher, check_params, :read) do
      {:ok, %{rows: []}} ->
        :ok

      {:ok, _} ->
        {:error,
         UpdateFailed.exception(
           resource: resource,
           reason:
             "bulk update would match multiple rows for one primary key (duplicate rows in graph?)"
         )}

      {:error, _} = error ->
        error
    end
  end

  defp run_update_set(
         query,
         label,
         set_str,
         changed_attrs,
         atomic_params,
         resource,
         return_records?,
         changeset
       ) do
    {cypher, where_params} = AshAge.Query.update_cypher(query, label, set_str)

    # Drop the changed-attribute reservation seeds (reserve_attr_params) so the
    # real SET values in `changed_attrs` win the merge. Filter/PK/tenant params
    # were allocated as `$paramN` SKIPPING attr names, so they survive — only the
    # `nil` seeds for changed attrs are removed.
    where_params = Map.drop(where_params, Map.keys(changed_attrs))
    params = changed_attrs |> Map.merge(where_params) |> Map.merge(atomic_params)

    case build_and_query(query, query.graph, cypher, params, {:write, resource}, n: :agtype) do
      {:ok, %{rows: rows}} ->
        modifying =
          Map.keys(changeset.attributes) ++
            Keyword.keys(changeset.atomics) ++ Ash.Resource.Info.primary_key(resource)

        update_query_result(
          resource,
          changeset,
          decode_records(resource, rows),
          return_records?,
          modifying
        )

      {:error, _} = error ->
        error
    end
  end

  defp update_query_result(resource, changeset, records, return_records?, modifying) do
    if changeset.context[:data_layer][:use_atomic_update_data?] do
      atomic_update_result(resource, changeset.data, records, modifying)
    else
      bulk_update_result(resource, records, return_records?)
    end
  end

  defp atomic_update_result(_resource, _original, [], _modifying), do: {:ok, []}
  defp atomic_update_result(_resource, original, [_record], []), do: {:ok, [original]}

  defp atomic_update_result(_resource, original, [record], modifying) do
    updated =
      original
      |> Map.merge(Map.take(record, modifying))
      |> Map.update!(:aggregates, &Map.merge(&1, record.aggregates))
      |> Map.update!(:calculations, &Map.merge(&1, record.calculations))

    {:ok, [updated]}
  end

  defp atomic_update_result(resource, _original, records, _modifying) do
    duplicate_pk_error(resource, length(records))
  end

  # Decode the vertices returned by a query.
  defp decode_records(resource, rows) do
    property_map = Info.property_map(resource)
    attribute_types = Info.attribute_types(resource)

    Enum.map(rows, fn [agtype_text] ->
      agtype_text
      |> Agtype.decode()
      |> Cast.vertex_to_resource_attrs(property_map, attribute_types)
      |> then(&struct(resource, &1))
    end)
  end

  # === Transaction Support ===

  @impl true
  def transaction(resource, fun, timeout \\ nil, reason \\ %{type: :custom, metadata: %{}}) do
    context = %{data_layer: reason[:data_layer_context]}
    execution = Info.execution(resource, context)
    execution = %{execution | timeout: timeout || execution.timeout}

    Info.with_transaction_execution(resource, execution, fn ->
      run_transaction(execution, fn ->
        if function_exported?(execution.repo, :on_transaction_begin, 1) do
          execution.repo.on_transaction_begin(reason)
        end

        fun.()
      end)
    end)
  end

  @impl true
  def in_transaction?(resource) do
    %{repo: repo} = Info.execution(resource)
    repo.in_transaction?()
  rescue
    error in RuntimeError ->
      if repo_lookup_error?(error), do: false, else: reraise(error, __STACKTRACE__)
  end

  @impl true
  def rollback(resource, value) do
    %{repo: repo} = Info.execution(resource)
    repo.rollback(value)
  end

  # === Filter/Sort/Limit/Offset ===

  @impl true
  def filter(query, filter, resource) do
    # Reserve every attribute name BEFORE translating the filter so the filter's
    # `$paramN` allocations (Query.add_param → next_param_key) can never pick a
    # name that a SET attribute uses. Without this, an attribute literally named
    # `param<N>` would share its `$paramN` ref between the WHERE and the SET on
    # the bulk-update path (filter translated here at query-build, before SET
    # attrs are known). The
    # per-record path already reserves changed_attrs in `changeset_where`; this
    # covers the bulk path + reads. Seeds are `nil` placeholders dropped before
    # the SET merge in run_update_query.
    query = reserve_attr_params(query, resource)

    case Filter.translate(filter, query) do
      {:ok, query, where_clause} ->
        {:ok, %{query | filters: query.filters ++ [where_clause]}}

      {:error, _} = error ->
        error
    end
  end

  @impl true
  def sort(query, sort, _resource) do
    sort_clauses =
      Enum.map(sort, fn
        {%Ash.Resource.Attribute{name: name}, direction} -> {name, direction}
        {name, direction} when is_atom(name) -> {name, direction}
      end)

    {:ok, %{query | sort: query.sort ++ sort_clauses}}
  end

  @impl true
  def limit(query, limit, _resource) do
    {:ok, %{query | limit: limit}}
  end

  @impl true
  def offset(query, offset, _resource) do
    {:ok, %{query | offset: offset}}
  end

  # === Helpers ===

  @doc false
  # Resolves the AGE graph for a write. Gated on the multitenancy STRATEGY, not on
  # `changeset.to_tenant` presence — `to_tenant` is populated for `:attribute`
  # resources too, so keying off it would misroute `:attribute` writes. For
  # `:context`, a nil/blank tenant FAILS CLOSED — there is no global graph, and
  # falling through to the base graph would be a silent cross-tenant write.
  def write_graph(resource, changeset) do
    if Ash.Resource.Info.multitenancy_strategy(resource) == :context do
      case Map.get(changeset, :to_tenant) do
        blank when blank in [nil, ""] -> {:error, :tenant_required}
        tenant -> {:ok, AshAge.Multitenancy.graph_name(resource, tenant)}
      end
    else
      {:ok, Info.graph(resource)}
    end
  end

  @doc false
  # Builds the `n.key = $key` SET fragment, validating every property key as an
  # AGE identifier before it is interpolated into the cypher body. Values are
  # always parameterized (referenced as `$key`), never interpolated.
  def set_clauses(props) do
    props
    |> Map.keys()
    |> Enum.map_join(", ", fn key ->
      key = AshAge.Migration.validate_identifier!(key)

      # Backtick-quote the property access: a property whose name collides with a
      # Cypher keyword (`count`, `label`) mis-parses when bare (AGE probe D-row;
      # the same fix the Cypher.Expr translator applies). Harmless for non-keywords.
      "n.`#{key}` = $#{key}"
    end)
  end

  defp validated_label(resource) do
    resource
    |> Info.label()
    |> AshAge.Migration.validate_identifier!()
  end

  # Returns `base`, or `base` with `_` appended until it is free in `taken`,
  # guaranteeing a param name that does not collide with a property key.
  defp unique_key(taken, base) do
    if Map.has_key?(taken, base), do: unique_key(taken, base <> "_"), else: base
  end

  # Resolves `[{pk_field, value}]` from the resource's primary key and the
  # changeset's ORIGINAL data — the identity of the row being updated/destroyed.
  # `get_data/2` (not `get_attribute/2`) is deliberate: a primary-key attribute
  # can be writable and included in an update's `accept` list, in which case
  # `get_attribute/2` would return the PENDING (new) value, and the WHERE clause
  # would match zero rows (the stored row still has the old value) instead of
  # matching the row being renamed. Values are serialized by attribute type so
  # the match param carries the stored wire form (binary-storage → `$age64$`
  # tag, dates → ISO8601) — a raw binary PK would otherwise never match.
  defp pk_pairs(resource, changeset) do
    types = Info.attribute_types(resource)

    resource
    |> Ash.Resource.Info.primary_key()
    |> Enum.map(fn field ->
      value = Ash.Changeset.get_data(changeset, field)
      {field, Cast.serialize_value(value, Map.get(types, field))}
    end)
  end

  defp stored_pk_fields(resource, pairs) do
    Enum.map(pairs, fn {field, value} -> {Info.property(resource, field), value} end)
  end

  @doc false
  # StaleRecord's message inspects its `filter` into logs (Ash stale_record.ex),
  # so the filter carries PK field NAMES only — values are redacted (they can be
  # PII or ciphertext; AGENTS.md rule 5). Public for the unit test and for
  # AshAge.Changes.DestroyEdge (same contract on the edge path).
  def redacted_filter(pairs) do
    Map.new(pairs, fn {field, _value} -> {field, "<redacted>"} end)
  end

  @doc false
  # Builds the primary-key WHERE clause and its params from `[{field, value}]`
  # pairs. Each key is validated as an AGE identifier before it is interpolated
  # into the cypher body; values are always parameterized (referenced as
  # `$match_<key>`). `reserved` is a map whose keys are param names already taken
  # (e.g. changed attributes in an update SET) so a match param can never collide.
  def pk_match_clause([], _reserved) do
    raise ArgumentError,
          "AshAge requires a primary key to match on for update/destroy, but the resource declares none"
  end

  def pk_match_clause(pk_pairs, reserved) do
    {clauses, params, _taken} =
      Enum.reduce(pk_pairs, {[], %{}, reserved}, fn {field, value}, {clauses, params, taken} ->
        key = field |> to_string() |> AshAge.Migration.validate_identifier!()
        param = unique_key(taken, "match_#{key}")

        {["n.`#{key}` = $#{param}" | clauses], Map.put(params, param, value),
         Map.put(taken, param, value)}
      end)

    {clauses |> Enum.reverse() |> Enum.join(" AND "), params}
  end

  @doc false
  # Translates changeset.filter (the tenant/policy scoping Ash attaches for
  # update/destroy) into an additional WHERE fragment, AND-ed with the PK match,
  # reusing the read path's Filter translator. Fails CLOSED on an untranslatable
  # filter — never silently drops scoping. `params` already holds the SET/match
  # params, so the accumulator's $paramN counter starts past them. Public (like
  # `write_graph/2`) so the fail-closed deny path is unit-testable without a DB.
  def changeset_where(changeset, base_where, params) do
    case changeset.filter do
      nil ->
        {:ok, base_where, params}

      filter ->
        query = %AshAge.Query{resource: Map.get(changeset, :resource), params: params}

        case Filter.translate(filter, query) do
          {:ok, %AshAge.Query{params: params}, ""} ->
            {:ok, base_where, params}

          {:ok, %AshAge.Query{params: params}, clause} ->
            {:ok, base_where <> " AND " <> clause, params}

          {:error, _} = err ->
            err
        end
    end
  end

  @doc false
  # Seeds every attribute name (string key, `nil` placeholder) into `query.params`
  # so `Query.add_param`'s `next_param_key` skips them when allocating `$paramN`
  # refs for filters / PK / tenant scoping. Structurally prevents a scoping
  # `$paramN` from sharing a name with a SET attr (`$<attr>`) — which, for an
  # attribute literally named `param<N>`, would bind one value to both the WHERE
  # and the SET. Existing real params
  # are preserved (Map.merge: `query.params` wins). The seeds are dropped from
  # `where_params` in `run_update_query` before the SET values merge.
  def reserve_attr_params(query, resource) do
    %{query | params: Map.merge(Info.parameter_reservations(resource), query.params)}
  end

  # Decodes the AGE result of an update's `MATCH ... SET ... RETURN n`. A returned
  # vertex is the updated row; an empty result means the WHERE (PK + scoping
  # filter) matched nothing — the record is gone or a filter excluded it, which is
  # `StaleRecord` per the Ash data-layer contract (NotFound is for identifier
  # lookups; StaleRecord is the record-mutation signal, and Ash's bulk paths
  # pattern-match it). Mirrors the reference ETS data layer.
  defp decode_update_result(resource, _filter, {:ok, %{rows: [[vertex_text]]}}) do
    property_map = Info.property_map(resource)
    attribute_types = Info.attribute_types(resource)

    attrs =
      vertex_text
      |> Agtype.decode()
      |> Cast.vertex_to_resource_attrs(property_map, attribute_types)

    {:ok, struct(resource, attrs)}
  end

  # Labels without the identity migration can contain duplicate keys and an
  # update can match two or more vertices. Fail closed with a
  # value-free reason (the count is structural) — never a FunctionClauseError
  # crossing the callback boundary. Destroy's [_ | _] clause already tolerates
  # this; update must not silently pick one row, so it errors instead. The SET
  # has already applied to every matched row by this point: Ash update actions
  # default `transaction?: true` (and this layer advertises :transact), which
  # rolls the multi-write back — a `transaction? false` action keeps it and
  # only surfaces this error.
  defp decode_update_result(resource, _filter, {:ok, %{rows: [_, _ | _] = rows}}) do
    {:error,
     UpdateFailed.exception(
       resource: resource,
       reason:
         "update matched #{length(rows)} rows for one primary key (duplicate rows in graph?)"
     )}
  end

  defp decode_update_result(resource, filter, {:ok, %{rows: []}}) do
    {:error, StaleRecord.exception(resource: resource, filter: filter)}
  end

  defp decode_update_result(_resource, _filter, {:error, _} = error), do: error

  # Decodes the AGE result of a destroy's `MATCH ... DETACH DELETE n RETURN n`. At
  # least one returned vertex means a row was deleted; an empty result means the
  # WHERE (PK + scoping filter) matched nothing and fails CLOSED as `StaleRecord`
  # (see decode_update_result/3 for why StaleRecord, not NotFound).
  defp decode_destroy_result(_resource, _filter, {:ok, %{rows: [_ | _]}}), do: :ok

  defp decode_destroy_result(resource, filter, {:ok, %{rows: []}}) do
    {:error, StaleRecord.exception(resource: resource, filter: filter)}
  end

  defp decode_destroy_result(_resource, _filter, {:error, _} = error), do: error

  @doc false
  def redact_db_error(:params_not_json_encodable),
    do: "query parameters not JSON-encodable (raw binary in a non-binary-typed value?)"

  def redact_db_error(_other), do: "database error"

  @doc false
  def normalize_db_error(%module{} = error, _kind)
      when module in [
             Ash.Error.Invalid,
             Ash.Error.Unknown,
             CreateFailed,
             InvalidAttribute,
             InvalidChanges,
             InvalidFilterValue,
             QueryFailed,
             StaleRecord,
             TenantRequired,
             UnknownError,
             UnsupportedFilter,
             UpdateFailed
           ],
      do: error

  def normalize_db_error(%Postgrex.Error{postgres: %{code: :serialization_failure}}, _kind),
    do: serialization_failure()

  def normalize_db_error(
        %Postgrex.Error{postgres: %{code: :unique_violation, constraint: name}},
        {:upsert, _resource, name}
      ),
      do: :identity_conflict

  def normalize_db_error(error, {:upsert, resource, _arbiter}),
    do: normalize_db_error(error, {:write, resource})

  def normalize_db_error(
        %Postgrex.Error{postgres: %{code: :unique_violation, constraint: name}} = error,
        {:write, resource}
      ) do
    case Identity.constraint_fields(resource, name) do
      {fields, message} ->
        errors = Enum.map(fields, &InvalidAttribute.exception(field: &1, message: message))
        Ash.Error.to_error_class(errors)

      nil ->
        normalize_db_error(error, :write)
    end
  end

  def normalize_db_error(error, {:write, _resource}), do: normalize_db_error(error, :write)

  def normalize_db_error(:params_not_json_encodable = reason, kind),
    do: invalid_query_input(kind, redact_db_error(reason))

  def normalize_db_error(%Postgrex.Error{postgres: %{code: code}}, kind)
      when kind in [:write, :raw] and is_map_key(@constraint_messages, code),
      do: InvalidChanges.exception(message: Map.fetch!(@constraint_messages, code))

  def normalize_db_error(%Postgrex.Error{postgres: %{code: code}}, kind)
      when code in @input_codes and kind != :setup,
      do: invalid_query_input(kind, "database rejected the input value")

  def normalize_db_error(error, _kind), do: UnknownError.exception(error: redact_db_error(error))

  defp invalid_query_input(:write, message), do: InvalidChanges.exception(message: message)
  defp invalid_query_input(_kind, message), do: InvalidFilterValue.exception(message: message)

  @doc false
  # The data layer builds SQL with Parameterized and supplies values as bindings.
  # Fixed catalog queries and the RLS GUC update also bind their values.
  # sobelow_skip ["SQL.Query"]
  def execute_query(repo, sql, params, kind, opts \\ [])

  def execute_query(%{repo: repo, timeout: timeout}, sql, params, kind, opts) do
    execute_query(repo, sql, params, kind, opts ++ timeout_options(timeout))
  end

  def execute_query(repo, sql, params, kind, opts) do
    case SQL.query(repo, sql, params, [log: false, telemetry_event: false] ++ opts) do
      {:ok, _} = result -> result
      {:error, error} -> {:error, normalize_db_error(error, kind)}
    end
  rescue
    error -> handle_database_exception(error, kind, __STACKTRACE__)
  catch
    :exit, {reason, {DBConnection.Holder, :checkout, _args}} ->
      {:error, normalize_db_error(reason, kind)}
  end

  defp serialization_failure do
    [
      postgres: %{
        code: "40001",
        severity: "ERROR",
        message: "could not serialize concurrent write"
      }
    ]
    |> Postgrex.Error.exception()
    |> Ash.Error.to_error_class()
  end

  defp timeout_options(nil), do: []
  defp timeout_options(timeout), do: [timeout: timeout]

  defp run_transaction(%{repo: repo, timeout: timeout}, fun) do
    case repo.transaction(fun, timeout_options(timeout)) do
      {:error, %module{} = error} when module in @driver_errors ->
        {:error, normalize_db_error(error, :write)}

      {:error, :rollback} ->
        {:error, normalize_db_error(:rollback, :write)}

      {:ok, {:error, %module{} = error}} when module in @driver_errors ->
        {:ok, {:error, normalize_db_error(error, :write)}}

      result ->
        result
    end
  rescue
    error -> handle_database_exception(error, :write, __STACKTRACE__)
  catch
    :exit, {reason, {DBConnection.Holder, :checkout, _args}} ->
      {:error, normalize_db_error(reason, :write)}
  end

  defp in_write_transaction(%{repo: repo} = execution, operation) do
    if repo.in_transaction?() do
      operation.()
    else
      run_transaction(execution, fn -> rollback_on_error(repo, operation.()) end)
      |> case do
        {:ok, result} -> result
        {:error, _} = error -> error
      end
    end
  end

  defp handle_database_exception(%module{} = error, kind, _stacktrace)
       when module in @driver_errors,
       do: {:error, normalize_db_error(error, kind)}

  defp handle_database_exception(error, kind, stacktrace) do
    if repo_lookup_error?(error) do
      {:error, normalize_db_error(error, kind)}
    else
      reraise error, stacktrace
    end
  end

  defp repo_lookup_error?(%RuntimeError{message: "could not lookup Ecto repo " <> _}), do: true
  defp repo_lookup_error?(_error), do: false

  @doc false
  # Identifies the offending attribute after encoding a bind document fails.
  def encode_check(props, resource \\ nil) do
    case Enum.find(props, fn {_key, value} -> match?({:error, _}, Parameterized.encode(value)) end) do
      nil -> :ok
      {key, _value} -> {:error, encoded_field(resource, key)}
    end
  end

  defp encoded_field(nil, key), do: String.to_existing_atom(key)
  defp encoded_field(resource, key), do: Map.fetch!(Info.property_map(resource), key)

  @doc false
  # First offending attribute name across a bulk batch's `{changeset, props}`
  # entries, or nil when every row passes encode_check/1.
  def first_encode_failure(entries, resource \\ nil) do
    Enum.find_value(entries, fn {_cs, props} ->
      case encode_check(props, resource) do
        {:error, attr} -> attr
        :ok -> nil
      end
    end)
  end

  defp encode_error(attr) do
    InvalidAttribute.exception(field: attr, message: redact_db_error(:params_not_json_encodable))
  end

  defp prepare_write(resource, graph, cypher, params, props) do
    case Parameterized.safe_build(graph, cypher, params, v: :agtype) do
      {:ok, _} = statement ->
        statement

      {:error, reason} ->
        {:error, write_encoding_error(reason, first_encode_failure([{nil, props}], resource))}
    end
  end

  defp write_encoding_error(reason, nil), do: normalize_db_error(reason, :write)
  defp write_encoding_error(_reason, attr), do: encode_error(attr)

  @doc false
  def build_and_query(repo, graph, cypher, params, kind, return_types \\ [v: :agtype]) do
    case Parameterized.safe_build(graph, cypher, params, return_types) do
      {:ok, {sql, pg_params}} -> execute_query(repo, sql, pg_params, kind)
      {:error, reason} -> {:error, normalize_db_error(reason, kind)}
    end
  end

  defp changeset_to_properties(resource, changeset) do
    types = Info.attribute_types(resource)
    properties = Info.attribute_map(resource)

    for {name, value} <- changeset.attributes,
        {:ok, property} <- [Map.fetch(properties, name)],
        into: %{} do
      {property, serialize_value(value, Map.fetch!(types, name))}
    end
  end

  @doc false
  def serialize_value(value, type), do: Cast.serialize_value(value, type)

  defp bulk_graph(resource, [{changeset, _props} | _]), do: write_graph(resource, changeset)

  # Defensive same-graph assertion for :context batches: Ash batches by tenant,
  # so a batch normally shares one `to_tenant`. A hand-assembled (or future
  # framework-path) MIXED batch would otherwise write every row to the FIRST
  # changeset's tenant graph — fail closed instead. :attribute / untenantied
  # resources share the configured graph; the check is a no-op for them.
  defp same_write_graph?(resource, graph, entries) do
    if Ash.Resource.Info.multitenancy_strategy(resource) == :context do
      entries |> Enum.all?(fn {cs, _} -> write_graph(resource, cs) == {:ok, graph} end)
    else
      true
    end
  end

  defp do_bulk_create(resource, graph, entries, %{upsert?: true} = opts, execution) do
    label = validated_label(resource)

    with {:ok, prepared} <- prepare_bulk_upserts(resource, graph, label, entries, opts) do
      in_write_transaction(execution, fn ->
        run_bulk_upserts(execution, resource, prepared, opts)
      end)
    end
  end

  defp do_bulk_create(resource, graph, entries, opts, execution) do
    label = validated_label(resource)
    return_records? = Map.get(opts, :return_records?, false)

    # Group by key-set so each UNWIND CREATE binds only the properties present
    # in that group.
    # Property maps are paired with their changeset so returned vertices can be
    # stamped with the changeset's bulk_create_index for Ash's record→changeset
    # mapping.
    with {:ok, groups} <- prepare_bulk_groups(resource, graph, label, group_bulk_entries(entries)) do
      run_bulk_groups(resource, execution, groups, return_records?)
    end
  end

  defp prepare_bulk_upserts(resource, graph, label, entries, opts) do
    entries
    |> Enum.reduce_while({:ok, []}, fn {changeset, _props} = entry, {:ok, acc} ->
      case prepare_upsert(resource, graph, label, entry, opts) do
        {:ok, prepared} -> {:cont, {:ok, [{changeset, prepared} | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, prepared} -> {:ok, Enum.reverse(prepared)}
      {:error, _} = error -> error
    end
  end

  defp run_bulk_upserts(repo, resource, entries, opts) do
    entries
    |> Enum.reduce_while({:ok, []}, fn {changeset, prepared}, {:ok, acc} ->
      repo
      |> run_upsert(resource, changeset, prepared, 3)
      |> bulk_upsert_result(changeset, opts, acc)
    end)
    |> bulk_upsert_records(Map.get(opts, :return_records?, false))
  end

  defp bulk_upsert_records({:ok, records}, true), do: {:ok, Enum.reverse(records)}
  defp bulk_upsert_records({:ok, _records}, false), do: :ok
  defp bulk_upsert_records({:error, _} = error, _return_records?), do: error

  defp bulk_upsert_result({:ok, {:upsert_skipped, _query, callback}}, changeset, opts, acc) do
    if opts[:return_records?] && opts[:return_skipped_upsert?] do
      case callback.() do
        {:ok, record} -> {:cont, {:ok, [put_bulk_metadata(record, changeset) | acc]}}
        {:error, %StaleRecord{}} -> {:cont, {:ok, acc}}
      end
    else
      {:cont, {:ok, acc}}
    end
  end

  defp bulk_upsert_result({:ok, record}, changeset, %{return_records?: true}, acc) do
    {:cont, {:ok, [put_bulk_metadata(record, changeset) | acc]}}
  end

  defp bulk_upsert_result({:ok, _record}, _changeset, _opts, acc), do: {:cont, {:ok, acc}}
  defp bulk_upsert_result({:error, _} = error, _changeset, _opts, _acc), do: {:halt, error}

  defp prepare_bulk_groups(resource, graph, label, groups) do
    groups
    |> Enum.reduce_while({:ok, []}, fn {keys, entries}, {:ok, acc} ->
      cypher = bulk_create_cypher(label, keys)
      rows = Enum.map(entries, fn {_changeset, props} -> props end)

      case Parameterized.safe_build(graph, cypher, %{"rows" => rows}, v: :agtype) do
        {:ok, statement} ->
          {:cont, {:ok, [{entries, statement} | acc]}}

        {:error, reason} ->
          {:halt, {:error, write_encoding_error(reason, first_encode_failure(entries, resource))}}
      end
    end)
    |> case do
      {:ok, prepared} -> {:ok, Enum.reverse(prepared)}
      {:error, _} = error -> error
    end
  end

  defp run_bulk_groups(resource, repo, groups, return_records?) do
    groups
    |> Enum.reduce_while({:ok, []}, fn {entries, statement}, {:ok, acc} ->
      case run_bulk_group(resource, repo, entries, statement, return_records?) do
        {:ok, records} -> {:cont, {:ok, Enum.reverse(records, acc)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, _records} when not return_records? -> :ok
      {:ok, records} -> {:ok, Enum.reverse(records)}
      {:error, error} -> {:error, error}
    end
  end

  # Runs one key-set group's UNWIND CREATE. `keys` are the property keys shared by
  # every row in the group; each is validated as an AGE identifier before it is
  # interpolated into the CREATE map. Row values are carried as a single list
  # param `$rows` (an agtype array of maps) — serialize_value has already tagged
  # binary/date values so they round-trip through Jason.encode! + AGE.
  defp bulk_create_cypher(label, keys) do
    create = vertex_pattern(label, keys, &"row.`#{&1}`")
    "UNWIND $rows AS row CREATE #{create} RETURN n"
  end

  defp run_bulk_group(resource, repo, group_entries, {sql, bindings}, return_records?) do
    case execute_query(repo, sql, bindings, {:write, resource}) do
      {:ok, %{rows: result_rows}} ->
        cond do
          not return_records? ->
            {:ok, []}

          # AGE CREATE per UNWIND row is 1:1, so the returned vertex count MUST
          # equal the group's row count. A mismatch is a should-never-happen
          # invariant, but zipping would silently truncate/misalign the
          # record→changeset mapping (corrupting bulk_create_index stamping), so
          # fail the whole batch LOUD instead — mirroring single-create's strict
          # row-shape match.
          length(result_rows) != length(group_entries) ->
            {:error,
             CreateFailed.exception(
               resource: resource,
               reason:
                 "bulk create returned #{length(result_rows)} rows for " <>
                   "#{length(group_entries)} changesets (row-count mismatch)"
             )}

          true ->
            {:ok, decode_bulk_records(resource, group_entries, result_rows)}
        end

      {:error, _} = error ->
        error
    end
  end

  # Decodes each returned vertex to a record and stamps it with its originating
  # changeset's bulk metadata (`bulk_create_index` + `bulk_action_ref`). UNWIND
  # preserves per-group input order, so the Nth returned vertex
  # corresponds to the Nth entry in this group; Ash then reassembles cross-group
  # order via `bulk_create_index`.
  defp decode_bulk_records(resource, group_entries, result_rows) do
    property_map = Info.property_map(resource)
    attribute_types = Info.attribute_types(resource)

    group_entries
    |> Enum.zip(result_rows)
    |> Enum.map(fn {{changeset, _props}, [vertex_text]} ->
      attrs =
        vertex_text
        |> Agtype.decode()
        |> Cast.vertex_to_resource_attrs(property_map, attribute_types)

      record = struct(resource, attrs)

      put_bulk_metadata(record, changeset)
    end)
  end

  defp put_bulk_metadata(%resource{} = record, changeset) do
    %{record | __meta__: %Metadata{state: :loaded, schema: resource}}
    |> BulkHelpers.put_metadata(changeset)
  end

  @doc false
  # Groups a list of `{changeset, property_map}` entries by their key-set (the set
  # of property keys), preserving intra-group input order. Returns
  # `[{keys, entries}]` where `keys` is the sorted list of that group's property
  # keys. Distinct key-sets become distinct groups so a bulk UNWIND never has to
  # null-fill a property absent from some rows.
  def group_bulk_entries(entries) do
    entries
    |> Enum.group_by(fn {_cs, props} -> props |> Map.keys() |> Enum.sort() end)
    |> Map.to_list()
  end

  @doc false
  # Group a list of bare property maps by key-set. Public seam for the unit test
  # of the grouping logic (no changesets, no DB). Returns `[{keys, rows}]`.
  def group_bulk_rows(rows) do
    rows
    |> Enum.map(fn props -> {nil, props} end)
    |> group_bulk_entries()
    |> Enum.map(fn {keys, entries} -> {keys, Enum.map(entries, fn {_cs, props} -> props end)} end)
  end

  defp with_changeset_rls(resource, changeset, fun) do
    execution = Info.changeset_execution(resource, changeset)

    with_rls(resource, changeset.to_tenant, execution, fn -> fun.(execution) end)
    |> unwrap_rls(resource)
  end

  @doc false
  def with_rls(resource, tenant, repo, fun) when is_atom(repo) do
    with_rls(resource, tenant, %{repo: repo, timeout: nil}, fun)
  end

  def with_rls(resource, tenant, execution, fun) do
    case Info.rls_guc(resource) do
      nil ->
        {:ok, fun.()}

      _guc when tenant in [nil, ""] ->
        {:error, :rls_tenant_required}

      guc ->
        rls_transaction(execution, guc, tenant, fn -> rollback_on_error(execution.repo, fun.()) end)
    end
  end

  defp rollback_on_error(repo, {:error, error}), do: repo.rollback(error)
  defp rollback_on_error(_repo, result), do: result

  @doc false
  def rls_transaction(repo, guc, tenant, fun) when is_atom(repo) do
    rls_transaction(%{repo: repo, timeout: nil}, guc, tenant, fun)
  end

  def rls_transaction(%{repo: repo} = execution, guc, tenant, fun) do
    run_transaction(execution, fn ->
      case execute_query(
             execution,
             "SELECT set_config($1, $2, true)",
             [guc, to_string(tenant)],
             :setup
           ) do
        {:ok, _} -> fun.()
        {:error, error} -> repo.rollback(error)
      end
    end)
  end

  @doc false
  def unwrap_rls({:ok, {:error, %module{} = error}}, _resource) when module in @driver_errors,
    do: {:error, normalize_db_error(error, :setup)}

  def unwrap_rls({:ok, result}, _resource), do: result

  def unwrap_rls({:error, :rls_tenant_required}, resource),
    do: {:error, TenantRequired.exception(resource: resource)}

  def unwrap_rls({:error, error}, _resource), do: {:error, normalize_db_error(error, :setup)}

  # === Telemetry span helpers (value-free metadata only) ===

  defp strategy(resource), do: Ash.Resource.Info.multitenancy_strategy(resource)
  defp tenant?(changeset), do: not is_nil(Map.get(changeset, :to_tenant))
  defp rls?(resource), do: not is_nil(Info.rls_guc(resource))
  defp row_count({:ok, records}), do: length(records)
  defp row_count(_), do: 0
  defp stale?({:error, %StaleRecord{}}), do: true
  defp stale?(_), do: false
end
