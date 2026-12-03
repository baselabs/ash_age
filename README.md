<!--
SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
SPDX-License-Identifier: MIT
-->

# ash_age

[![Run in Livebook](https://livebook.dev/badge/v1/blue.svg)](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Fbaselabs%2Fash_age%2Fmaster%2Fnotebooks%2Fgetting_started.livemd)

**An [Ash Framework](https://hexdocs.pm/ash) data layer for [Apache AGE](https://age.apache.org) — model your Ash resources as a property graph (vertices and edges) inside the PostgreSQL you already run.**

Apache AGE adds openCypher graph queries to PostgreSQL. `ash_age` maps Ash
resources onto it: a resource becomes a labeled vertex, its relationships become
real graph edges, and reachability questions become bounded traversals — all
behind the full Ash stack (actions, changes, policies, multitenancy, code
interfaces) and running on your existing `Ecto.Repo`. There is no separate graph
database to deploy or operate.

## Why ash_age

- **Graph modeling in Ash.** Edges are first-class and traversals are
  depth-bounded — reachability without hand-written recursive CTEs.
- **On the Postgres you already have.** Reuses the Ecto connection pool; no new
  datastore, driver, or operational surface.
- **The whole Ash stack still applies.** Actions, changes, calculations,
  policies, multitenancy, and code interfaces all work over graph-backed
  resources.
- **Secure by construction.** Every value is bound as a query parameter, every
  interpolated identifier is validated, database errors are redacted, and
  classified attributes are checked by compile-time verifiers.

## Capabilities

| Area | What you get |
|------|--------------|
| **CRUD & bulk** | Resources as labeled vertices; `Ash.bulk_create` via `UNWIND`; bulk destroy by query (`destroy_query`); single and bulk upserts with PostgreSQL unique indexes; single and composite primary keys |
| **Aggregates** | `count` / `sum` / `avg` / `min` / `max` / `exists` over the resource's own records, with sub-filters |
| **Atomic updates** | `Ash.Expr` atomics translate to Cypher — `Ash.update`/`bulk_update` via `update_query`, `Ash.update_many` (distinct changes per record) via `update_many` |
| **Edges** | Create/destroy graph edges from actions, edge properties, incoming / outgoing / undirected |
| **Traversal** | Bounded variable-length traversal as an Ash manual relationship — per-source dedup, cardinality-aware |
| **Multitenancy** | Both Ash strategies — `:attribute` (one tenant-filtered graph) and `:context` (graph-per-tenant) — plus opt-in DB-enforced Row-Level Security |
| **Sensitive data** | Fail-closed classification verifiers; deterministic-encryption equality search on ciphertext |
| **Filtering** | `eq` / `not_eq` / `in` / `is_nil`, ranges, boolean and nested expressions, `contains` / `string_starts_with` / `string_ends_with` (case-sensitive), sort, limit, offset |
| **Pagination** | Offset **and** keyset pagination — keyset compiles to a filter (`WHERE rank > $x`), avoiding the deep-page `SKIP N` cost of offset |
| **Raw Cypher** | `AshAge.cypher/5` parameterized escape hatch for queries the DSL can't express |
| **Telemetry** | A `:telemetry` span on every operation, with metadata guaranteed free of values and secrets |

> `2.0` — the public API is stable and follows [semantic versioning](https://semver.org). Upgrading from `1.x`? See the [CHANGELOG](CHANGELOG.md) "⚠ Changed (breaking)" notes — `bulk_destroy`/`bulk_update` with a query now need the tenant on the query.

## Installation

Add to your `mix.exs`:

```elixir
def deps do
  [
    {:ash_age, "~> 3.0"}
  ]
end
```

Then let the installer wire everything (with [Igniter](https://hex.pm/packages/igniter) — the Ash-ecosystem code generator — in your dev deps):

```console
$ mix igniter.install ash_age
```

The installer finds your Ecto repo, registers agtype in its Postgrex types
definition, and adds AGE session setup after any existing connection hook.
It defaults Ash's string-length basis to `:codepoints` when the project has
no setting. If the project has several repos, pass `--repo MyApp.GraphStore`.
Without Igniter, `mix ash_age.install` prints manual setup instructions.

### Compatibility

Tested against **Apache AGE 1.6.0 on PostgreSQL 16** (the `apache/age:release_PG16_1.6.0`
image, pinned by digest in CI). Other PostgreSQL majors with a matching AGE build are
expected to work but are not covered by CI.

## Usage

The Quick Start below gets a resource reading and writing to a graph. For the
complete reference, see the [DSL reference](documentation/dsls/DSL-AshAge.DataLayer.md),
[usage-rules.md](usage-rules.md) (the full behavioral contract), the
[testing guide](documentation/testing.md), and the
[troubleshooting guide](documentation/troubleshooting.md).

### A database to develop against

The repo ships a compose file with Apache AGE on `localhost:5462`:

```console
$ docker compose up -d
$ AGE_DATABASE_URL=postgres://postgres:postgres@localhost:5462/ash_age_test mix test
```

`mix test.unit` runs the no-database lane, `mix test.integration` the live-AGE
lane (see [`.env.example`](https://github.com/baselabs/ash_age/blob/master/.env.example)
in the repo). CI pins the same image by digest, so
local and CI run the same AGE build. A [dev container](https://github.com/baselabs/ash_age/tree/master/.devcontainer) with the
database pre-wired is included for Codespaces / VS Code.

### Quick Start

1. Ensure Apache AGE extension is installed in PostgreSQL

2. Register Postgrex types for AGE's `agtype`:

```elixir
# Postgrex.Types.define/3 defines the module itself — call it at the top level
# of the file (no `defmodule` wrapper of the same name).
Postgrex.Types.define(
  MyApp.PostgrexTypes,
  [AshAge.Postgrex.AgtypeExtension] ++ Ecto.Adapters.Postgres.extensions(),
  []
)
```

3. Configure your Repo with the AGE session hook and types module:

```elixir
config :my_app, MyApp.Repo,
  after_connect: {AshAge.Session, :setup, []},
  types: MyApp.PostgrexTypes
```

This sets `search_path` to `public, ag_catalog, "$user"` and loads the AGE
extension on each connection. (`public` must be first to prevent shadowing
Ecto's `schema_migrations` table.)

4. Create an AGE graph via migration:

```elixir
defmodule MyApp.Repo.Migrations.CreateAgeGraph do
  use Ecto.Migration
  import AshAge.Migration

  def up do
    create_age_graph("my_graph")
    create_vertex_label("my_graph", MyApp.MyEntity)
  end

  def down do
    drop_age_graph("my_graph")
  end
end
```

5. Define Ash resources using AshAge.DataLayer:

```elixir
defmodule MyApp.MyEntity do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: AshAge.DataLayer

  age do
    graph :my_graph
    repo MyApp.Repo
    label :Entity
  end

  attributes do
    uuid_primary_key :id
    attribute :tenant_id, :uuid, allow_nil?: false
    attribute :label, :string, allow_nil?: false
    attribute :properties, :map, default: %{}
  end

  actions do
    defaults [:read, :create, :update, :destroy]
  end
end
```

Run `mix ecto.migrate` after defining the resource.

### Atomic Updates

`Ash.Expr`-based atomic updates translate to Cypher and run as single
statements — no read-modify-write. Arithmetic (`+ - * /`), comparisons, boolean
logic, `if/expr`, and string functions (`to_lower`, `trim`, `starts_with`,
`ends_with`, `contains`, `<>` concat) are supported; anything else fails closed.
AGE cannot raise structured Ash errors from inside a Cypher expression. Checked
casts and potentially nil expressions on required fields are rejected. Actions
that need record-level validation can declare `require_atomic? false` and use
Ash changes and validations on the record update path.

```elixir
# Single record: increment a counter atomically.
Ash.Changeset.for_update(counter, :update)
|> Ash.Changeset.atomic_update(:count, Ash.Expr.expr(count + 1))
|> Ash.update!()

# Bulk: apply one expression to every matched record (one Cypher statement).
Ash.bulk_update(
  Counter |> Ash.Query.filter(active == true),
  :update,
  %{},
  atomic_update: %{count: Ash.Expr.expr(count + 1)}
)
```

For multitenant `bulk_update` / `bulk_destroy` with a query, set the tenant on
the **query** (`Ash.Query.set_tenant/2`) — Ash's atomic-bulk dispatch reads
`query.tenant`:

```elixir
Counter
|> Ash.Query.for_read(:read)
|> Ash.Query.filter(active == true)
|> Ash.Query.set_tenant(tenant)
|> then(&Ash.bulk_destroy(&1, :destroy, %{}, tenant: tenant))
```

`Ash.update_many` (distinct changes per record) batches by shared change shape —
records sharing the same atomic expression and filter collapse into one Cypher.

### Edges

Graph edges connect vertices. Define them in the `age` block:

```elixir
age do
  graph :my_graph
  repo MyApp.Repo
  
  edge :related_to do
    label :RELATES_TO
    direction :outgoing
    destination MyApp.RelatedEntity
    properties [:weight]
  end
end
```

Declare an Ash relationship named `:related_to` pointing to `MyApp.RelatedEntity`.

Create and destroy edges via changes:

```elixir
actions do
  create :create_with_relation do
    argument :related_id, :uuid
    change {AshAge.Changes.CreateEdge, edge: :related_to, to: :related_id}
  end
  
  destroy :remove_relation do
    argument :related_id, :uuid
    change {AshAge.Changes.DestroyEdge, edge: :related_to, to: :related_id}
  end
end
```

Edges are atomic with their source vertex write, tenant-isolated, and fail closed
on endpoint not found. Edge property values come from same-named action arguments.
See `usage-rules.md` for constraints (single-PK destinations) and direction semantics.

### Traversal

Bounded variable-length graph traversal is an Ash manual relationship via
`AshAge.ManualRelationships.Traverse`:

```elixir
has_many :descendants, MyApp.Node do
  manual {AshAge.ManualRelationships.Traverse,
          edge_label: :LINK, direction: :outgoing, min_depth: 1, max_depth: 3}
end
```

`direction` may be `:outgoing`, `:incoming`, or `:both` (undirected). `max_depth`
is required and bounded (unbounded `*` is forbidden). Loading yields a source-PK-keyed
map of destination records, deduped per source and cardinality-aware, with single or
composite primary keys. Tenancy is fail-closed: `:context` scopes to the per-tenant
graph, and `:attribute` scopes every node on the path by the tenant discriminator (via
a fixed-length UNION expansion, since this AGE build lacks `ALL(nodes(p))`). See
`usage-rules.md` for options and telemetry.

### Raw Cypher

For queries the DSL can't express, `AshAge.cypher/5` runs parameterized Cypher and
decodes each cell:

```elixir
AshAge.cypher(MyApp.Repo, "my_graph",
  "MATCH (n:Person)-[:KNOWS*1..2]->(m) WHERE n.id = $id RETURN m",
  %{"id" => person_id},
  [{:m, :agtype}])
#=> {:ok, [%{m: %AshAge.Type.Vertex{...}}, ...]}
```

Values reach AGE only as `$` params; the `graph` name is identifier-checked. Each cell
decodes to a `%Vertex{}`/`Edge{}`/`Path{}` or a scalar; a bare aggregate (`collect(n)`)
returns as its raw agtype string (use `UNWIND`). The `graph` you pass is the tenant
isolation boundary. See `usage-rules.md` for the full contract.

### Bulk Create

`Ash.bulk_create` is now supported via `UNWIND` grouping. Rows are grouped by
their key-set so sparse rows don't null-fill to match others. Record order is
preserved, and failures are atomic per batch. See `usage-rules.md` for transaction
semantics and tenant handling.

### Pagination

Both Ash pagination strategies work: **offset** (`SKIP .. LIMIT ..`) and **keyset**.
Declare `pagination keyset?: true` on a read action and page with
`Ash.read(Resource, page: [limit: n, after: keyset])` exactly as you would on any
other Ash data layer.

```elixir
actions do
  # Omit :read here so the explicit action below is the unique read.
  defaults [:create, :update, :destroy]

  read :read do
    primary? true
    pagination keyset?: true, default_limit: 100
  end
end
```

Keyset works without a data-layer-native keyset capability: AshAge does not declare
`can?(:keyset)`, so Ash rewrites `page: [after: <keyset>]` into a compound sort +
filter expression — `(rank > $x) OR (rank = $x AND id > $y)`, fully parameterized —
which AshAge answers with the same comparison and boolean operators it already
supports. Prefer keyset for large result sets: a keyset page filters with `WHERE`
instead of walking and discarding the rows a deep `SKIP N` page skips.

### Multitenancy

Both Ash strategies are supported. **`:attribute`** (one graph, tenant-filtered)
works through Ash core — just declare `multitenancy do strategy :attribute;
attribute :org_id end` (don't list the attribute in `age do skip` or an action's
`accept`). **`:context`** gives graph-per-tenant physical isolation: declare
`strategy :context`, then provision each tenant's graph up front —

```elixir
graph = AshAge.tenant_graph(MyApp.Entity, tenant)
AshAge.Migration.provision_tenant(MyApp.Repo, graph, resources: [MyApp.Entity])
```

Tenant/policy filters are enforced on `update`/`destroy` (not just reads). See
`usage-rules.md` for the graph-name encoder, the `tenant_graph` MFA override, and
strategy trade-offs.

For `:attribute` resources, an opt-in `rls_guc` option adds PostgreSQL Row-Level
Security as a DB-enforced read-confidentiality backstop beneath the app-layer tenant
filter (enabled via `AshAge.Migration.enable_tenant_rls/2`). It is read/target-side
only — AGE `cypher()` CREATE bypasses `WITH CHECK` — and requires the app's DB role
to be a non-superuser without `BYPASSRLS`. See the "Multitenancy — DB-enforced RLS"
section of `usage-rules.md` for the full contract.

### Sensitive Data

Classify attributes whose plaintext must never reach the graph; store
app-side-encrypted bytes (AshCloak/Cloak) in `:binary` attributes:

```elixir
age do
  graph :my_graph
  repo MyApp.Repo
  sensitive [:ssn]  # verifier-enforced: binary-storage-typed or skipped
end
```

Deterministic ciphertext is equality-searchable (`eq`/`not_eq`/`in` — ash_age
encodes filter values to the same encoded form it stores); range filters and
sort on binary attributes are rejected rather than silently wrong. Erasure is
`DETACH DELETE`; crypto-shred means destroying the app-side key. Verifier
errors surface as compiler diagnostics (Spark-wide behavior) — build with
`--warnings-as-errors` to make them blocking. See `usage-rules.md`
"Sensitive Data" for the full guidance (AshPaperTrail, maps, migration notes).

### Telemetry

Every data-layer operation emits a `:telemetry.span`:

```
[:ash_age, :read | :create | :bulk_create | :upsert | :update | :update_query | :update_many | :destroy | :aggregate | :create_edge | :destroy_edge | :traverse | :cypher, :start | :stop | :exception]
```

```elixir
:telemetry.attach(
  "ash-age",
  [:ash_age, :create, :stop],
  fn _event, %{duration: d}, meta, _ -> IO.inspect({d, meta.result}) end,
  nil
)
```

Metadata is **value-free** — schema identifiers, counts, booleans, and DSL enums
only (`resource`, `multitenancy`, `tenant?`, `result`, `row_count`, `direction`,
…); never a PK/property value, error reason, Cypher, or the tenant-derived graph
name. The one exception is `:exception` spans (programmer/config raises), whose
Erlang-standard `kind`/`reason`/`stacktrace` are telemetry-span data and sit
outside the value-free contract. See `usage-rules.md` for the full per-op
metadata catalog.

## Mix Tasks

- **`mix ash_age.install`**: Write the setup wiring with Igniter, or print step-by-step instructions without it
- **`mix ash_age.gen.migration NAME`**: Generate a timestamped AGE migration per repo. Repeat `-r MyApp.Repo` to select repos, or use the configured Ecto repos by default. Pass `--resource MyApp.Entity` to include identity indexes in the resource's repo.
- **`mix ash_age.verify`**: Verify AGE extension, search_path, and graph existence

## Development

See the [contributor guide](CONTRIBUTING.md) for setup, testing, and the `mix check` CI gate.

## Documentation

- **CONTRIBUTING.md** — Contribution guidelines
- **LICENSE** — MIT License
- **usage-rules.md** — usage rules for AI coding agents; it ships in the hex
  package, so a consuming app can pull it in with `mix usage_rules.sync ash_age`
  (see the [usage_rules](https://hex.pm/packages/usage_rules) package)

## License

MIT
