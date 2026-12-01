# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Migration do
  @moduledoc """
  Migration helpers for Apache AGE graph database.

  Provides functions to create and drop AGE graphs, labels, and indexes
  within Ecto migrations.

  ## Usage

      defmodule MyApp.Repo.Migrations.CreateAgeGraph do
        use Ecto.Migration
        import AshAge.Migration

        def up do
          create_age_graph("my_graph")
          create_vertex_label("my_graph", MyApp.Entity)
          create_edge_label("my_graph", "RELATES_TO")
          create_vertex_index("my_graph", "Entity", "tenant_id")
        end

        def down do
          drop_age_graph("my_graph")
        end
      end
  """

  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAge.DataLayer
  alias AshAge.DataLayer.Info
  alias AshAge.Identity
  alias Ecto.Adapters.SQL
  alias Spark.Options.ValidationError

  defmodule ProvisionOptions do
    @moduledoc false
    alias AshAge.Migration

    identifier = {:custom, Migration, :validate_identifier, []}
    resource = {:custom, Migration, :validate_resource, []}

    use Spark.Options.Validator,
      schema: [
        vlabels: [type: {:list, identifier}, default: []],
        resources: [type: {:list, resource}, default: []],
        elabels: [type: {:list, identifier}, default: []]
      ]
  end

  @doc """
  Creates an AGE graph with the given name.

  Idempotent — checks `ag_catalog.ag_graph` before creating.
  """
  @spec create_age_graph(String.t()) :: :ok
  def create_age_graph(graph_name) do
    validate_identifier!(graph_name)

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (SELECT 1 FROM ag_catalog.ag_graph WHERE name = '#{graph_name}') THEN
        PERFORM ag_catalog.create_graph('#{graph_name}');
      END IF;
    END $$;
    """)

    :ok
  end

  @doc """
  Drops an AGE graph and all its data.
  """
  @spec drop_age_graph(String.t()) :: :ok
  def drop_age_graph(graph_name) do
    validate_identifier!(graph_name)
    execute("SELECT ag_catalog.drop_graph('#{graph_name}', true)")
    :ok
  end

  @doc """
  Creates a vertex label in the given graph. Pass an AshAge resource to create
  its primary-key and identity indexes, including on a label that already exists.
  A label name alone creates a label for raw Cypher use.

  Idempotent — checks `ag_catalog.ag_label` before creating.
  """
  @spec create_vertex_label(String.t() | atom(), String.t() | atom()) :: :ok
  def create_vertex_label(graph_name, resource_or_label) do
    graph = validate_identifier!(graph_name)
    graph |> vertex_ddl(resource_or_label) |> Enum.each(&execute/1)

    :ok
  end

  @doc """
  Creates an edge label in the given graph.

  Idempotent — checks `ag_catalog.ag_label` before creating.
  """
  @spec create_edge_label(String.t(), String.t()) :: :ok
  def create_edge_label(graph_name, label) do
    validate_identifier!(graph_name)
    validate_identifier!(label)

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM ag_catalog.ag_label
        WHERE name = '#{label}'
          AND graph = (SELECT graphid FROM ag_catalog.ag_graph WHERE name = '#{graph_name}')
      ) THEN
        PERFORM ag_catalog.create_elabel('#{graph_name}', '#{label}');
      END IF;
    END $$;
    """)

    :ok
  end

  @doc """
  Creates an index on a vertex property.

  Uses `ag_catalog.agtype_access_operator()` instead of the `->>` operator
  because `public` comes before `ag_catalog` in the search path.
  """
  @spec create_vertex_index(String.t(), String.t(), String.t()) :: :ok
  def create_vertex_index(graph_name, label, property) do
    validate_identifier!(graph_name)
    validate_identifier!(label)
    validate_identifier!(property)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_#{graph_name}_#{label}_#{property}
    ON #{graph_name}.#{label}
    USING btree (ag_catalog.agtype_access_operator(properties, '#{property}'))
    """)

    :ok
  end

  @doc """
  Creates an index on an edge property.

  Uses `ag_catalog.agtype_access_operator()` instead of the `->>` operator
  because `public` comes before `ag_catalog` in the search path.
  """
  @spec create_edge_index(String.t(), String.t(), String.t()) :: :ok
  def create_edge_index(graph_name, label, property) do
    validate_identifier!(graph_name)
    validate_identifier!(label)
    validate_identifier!(property)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_#{graph_name}_#{label}_#{property}
    ON #{graph_name}.#{label}
    USING btree (ag_catalog.agtype_access_operator(properties, '#{property}'))
    """)

    :ok
  end

  @doc false
  def validate_identifier!(name) when is_binary(name) do
    unless identifier?(name) do
      raise ArgumentError,
            "invalid AGE identifier: #{inspect(name)}. " <>
              "Must start with a letter or underscore and contain only alphanumeric characters and underscores."
    end

    name
  end

  def validate_identifier!(name) when is_atom(name) do
    validate_identifier!(Atom.to_string(name))
  end

  @doc """
  The single identifier-shape predicate every compile-time check shares with the
  runtime `validate_identifier!/1` (one owner — the regex is not re-declared in
  transformers/verifiers).
  """
  def identifier?(name) when is_binary(name),
    do: Regex.match?(~r/\A[a-zA-Z_][a-zA-Z0-9_]*\z/, name)

  def identifier?(name) when is_atom(name), do: identifier?(Atom.to_string(name))

  def identifier?(_name), do: false

  @doc false
  def validate_identifier(name) do
    if name not in [nil, true, false] and identifier?(name) do
      {:ok, name}
    else
      {:error, "expected a valid AGE identifier"}
    end
  end

  @doc false
  def validate_resource(resource) do
    if ResourceInfo.resource?(resource) and Ash.DataLayer.data_layer(resource) == DataLayer do
      {:ok, resource}
    else
      {:error, "expected an AshAge resource"}
    end
  end

  @doc false
  # Validates a PostgreSQL custom GUC name (`namespace.name`). Postgres requires a
  # dot for a custom (unreserved) parameter; both segments follow identifier rules.
  # Raises a value-free ArgumentError (fail-closed) — the GUC feeds `set_config`/
  # policy DDL. The runtime `set_config` binds it as a parameter too (defense-in-depth).
  def validate_guc!(name) when is_binary(name) do
    unless guc?(name) do
      raise ArgumentError,
            "invalid GUC name: #{inspect(name)}. Expected a namespaced custom GUC " <>
              "like \"ash_age.tenant_id\" (two identifier segments joined by a single dot)."
    end

    name
  end

  @doc false
  def guc?(name) when is_binary(name),
    do: Regex.match?(~r/\A[a-zA-Z_][a-zA-Z0-9_]*\.[a-zA-Z_][a-zA-Z0-9_]*\z/, name)

  def guc?(_name), do: false

  @doc """
  Idempotently provisions a tenant's AGE graph and its vertex/edge labels at
  runtime (host-invoked in a tenant-onboarding flow, or from a migration).

  Unlike the `create_*` helpers above (which use `Ecto.Migration.execute/1` and
  only run inside a migration), this uses `Ecto.Adapters.SQL.query!/3`, so it
  works at runtime too. `graph_name` and every label are validated as AGE
  identifiers before interpolation — the intended caller derives `graph_name`
  from `AshAge.tenant_graph/2` over adversarial tenant input.

  `opts`:
    * `:vlabels` — vertex labels to create (default `[]`)
    * `:resources` — AshAge resources whose vertex labels and identity indexes to create (default `[]`)
    * `:elabels` — edge labels to create (default `[]`)

  Idempotent: guarded by `IF NOT EXISTS` against `ag_catalog`, so re-runs are
  no-ops.
  """
  @spec provision_tenant(module(), String.t(), keyword()) :: :ok
  def provision_tenant(repo, graph_name, opts \\ []) do
    options = ProvisionOptions.validate!(opts)
    graph = validate_identifier!(graph_name)
    elabels = Enum.map(options.elabels, &validate_identifier!/1)
    vertices = Enum.flat_map(options.vlabels ++ options.resources, &vertex_ddl(graph, &1))

    {:ok, :ok} =
      repo.transaction(fn ->
        run(repo, """
        DO $$
        BEGIN
          IF NOT EXISTS (SELECT 1 FROM ag_catalog.ag_graph WHERE name = '#{graph}') THEN
            PERFORM ag_catalog.create_graph('#{graph}');
          END IF;
        END $$;
        """)

        Enum.each(vertices, &run(repo, &1))
        Enum.each(elabels, &run(repo, label_ddl(graph, &1, "create_elabel")))
      end)

    :ok
  end

  @doc """
  Idempotently enables DB-enforced RLS on a resource's label table (host-invoked,
  runtime SQL). Emits ENABLE + FORCE ROW LEVEL SECURITY, a functional btree index
  on the tenant discriminator, and an expression policy over `properties` (NOT a
  generated column — those segfault AGE `cypher()` writes). The policy is
  fail-closed: a blank/unset GUC (`current_setting(guc,true) = ''`) matches nothing.

  Read/target-side only: AGE `cypher()` CREATE bypasses `WITH CHECK`, so cross-tenant
  INSERT is not RLS-denied (the `:attribute` app-layer force-set owns that). The DB
  role must be a non-superuser without BYPASSRLS or RLS silently no-ops.

  Prefer `enable_tenant_rls/2`, which derives every argument from the resource DSL.
  """
  @spec enable_tenant_rls(module(), String.t(), String.t(), String.t(), String.t()) :: :ok
  def enable_tenant_rls(repo, graph, label, tenant_property, guc) do
    graph
    |> rls_ddl(label, tenant_property, guc)
    |> Enum.each(&run(repo, &1))

    :ok
  end

  @doc """
  Resource-derived `enable_tenant_rls`: reads graph, label, tenant property, and GUC
  from the resource's `age`/`multitenancy` DSL. The drift-free default — the policy
  it writes always matches what the data layer sets at runtime.
  """
  @spec enable_tenant_rls(module(), module()) :: :ok
  def enable_tenant_rls(repo, resource) do
    guc = Info.rls_guc(resource)

    if is_nil(guc) do
      raise ValidationError,
        key: :rls_guc,
        message: "#{inspect(resource)} does not declare `age do rls_guc ... end`"
    end

    attribute = ResourceInfo.multitenancy_attribute(resource)

    enable_tenant_rls(
      repo,
      to_string(Info.graph(resource)),
      to_string(Info.label(resource)),
      Info.property(resource, attribute),
      guc
    )
  end

  @doc false
  # Pure DDL builder (unit-tested without a DB). Every identifier is
  # validate_identifier!-checked and the GUC validate_guc!-checked before
  # interpolation; values never appear (the GUC is a schema name, not a value).
  def rls_ddl(graph, label, tenant_property, guc) do
    g = validate_identifier!(graph)
    l = validate_identifier!(label)
    p = validate_identifier!(tenant_property)
    guc = validate_guc!(guc)

    # AGE casts string scalars to their plain text, including any literal quotes.
    extract = ~s|ag_catalog.agtype_access_operator(properties, '"#{p}"'::agtype)::text|

    setting = "current_setting('#{guc}', true)"
    predicate = "#{setting} <> '' AND #{extract} = #{setting}"

    [
      ~s|ALTER TABLE #{g}."#{l}" ENABLE ROW LEVEL SECURITY|,
      ~s|ALTER TABLE #{g}."#{l}" FORCE ROW LEVEL SECURITY|,
      """
      CREATE INDEX IF NOT EXISTS idx_#{g}_#{l}_rls_#{p}
      ON #{g}."#{l}" USING btree ((#{extract}))
      """,
      """
      DO $do$
      BEGIN
        IF NOT EXISTS (
          SELECT 1 FROM pg_policies
          WHERE schemaname = '#{g}' AND tablename = '#{l}' AND policyname = 'ash_age_tenant_isolation'
        ) THEN
          EXECUTE $ddl$
            CREATE POLICY ash_age_tenant_isolation ON #{g}."#{l}"
              USING (#{predicate})
              WITH CHECK (#{predicate})
          $ddl$;
        END IF;
      END $do$;
      """
    ]
  end

  # Shares the shape of create_vertex_label/create_edge_label but targets a runtime
  # connection. `graph` and `label` are already validate_identifier!-checked.
  defp label_ddl(graph, label, create_fn) do
    """
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM ag_catalog.ag_label
        WHERE name = '#{label}'
          AND graph = (SELECT graphid FROM ag_catalog.ag_graph WHERE name = '#{graph}')
      ) THEN
        PERFORM ag_catalog.#{create_fn}('#{graph}', '#{label}');
      END IF;
    END $$;
    """
  end

  defp vertex_ddl(graph, resource_or_label) do
    if ResourceInfo.resource?(resource_or_label) do
      label = resource_or_label |> Info.label() |> validate_identifier!()
      indexes = Identity.indexes(resource_or_label, graph, if_not_exists: true)
      [label_ddl(graph, label, "create_vlabel") | Enum.map(indexes, & &1.create)]
    else
      [label_ddl(graph, validate_identifier!(resource_or_label), "create_vlabel")]
    end
  end

  # The private callers generate DDL from validated names and fixed SQL clauses.
  # sobelow_skip ["SQL.Query"]
  defp run(repo, sql), do: SQL.query!(repo, sql, [])

  defp execute(sql) do
    Ecto.Migration.execute(sql)
  end
end
