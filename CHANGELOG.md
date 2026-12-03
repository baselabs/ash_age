<!--
SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
SPDX-License-Identifier: MIT
-->

# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [3.0.0] - 2026-12-03

### Changed

- Run contributor checks with `mix check`, including Spark formatting, Sobelow, and REUSE licensing.
- Qualify the Hex package and docs in CI, use the shared Hex action to publish and verify
  those archives, and use package-scoped release tags for new versions.
- Run every CI step under bash with `pipefail`; `scripts/toolchain.sh` is the shared toolchain reader byte for byte (bash, `set -euo pipefail`, mode 755) and is called by path.
- **Requires Elixir 1.17 or later.** The declared `~> 1.15` was never tested, and current Ash
  releases require Elixir 1.17. CI proves the floor (Elixir 1.17.0 on Erlang/OTP 26,
  dependencies resolved fresh) beside the pinned default and compatibility toolchains.

### Fixed

- Discover installer repos from Ecto declarations and configuration. Accept `--repo` to select
  the target and report unresolved selections as Igniter issues.

- Compose existing repo connection hooks with AGE session setup during installation.

- Register agtype in existing Postgrex types definitions while preserving their extensions and
  options.

- Preserve the host's configured Ash string-length basis during installation.

- Generate an AGE migration for each selected Ecto repo, with identity indexes in the resource's repo.

- Accept Ecto's `--no-compile` and `--no-deps-check` flags when generating AGE migrations.

- Honor `:ecto_sql`'s configured `:migration_module` in both AGE migration templates.

- Use Ash errors for invalid pagination, record matching, and stored property conversion.
- Report invalid identity declarations as Spark DSL errors and reject unknown index options.

- Point graph, label, stored-property, tenant, and sensitivity diagnostics at their declarations.
- Describe request-key admission and response replay in the graph write and webhook guides.

- Diagnose non-repo modules and malformed RLS setting names at the resource declaration.

- Reject unknown or invalid traversal and tenant provisioning options, with declaration locations
  for traversal DSL errors.

- Diagnose invalid edge declarations and edge change options at the resource declaration.

- Load same-resource aggregates on records using the aggregate's own filter and tenant scope.
- Apply sort, offset, and limit to the rows used by direct aggregates.
- Honor aggregate result types and defaults, resolve fieldless distinct counts by primary key,
  and return unsupported filter errors through Ash's non-bang APIs.
- Stop existence scans at the first match and evaluate aggregates with the same filter together.

- Honor Ash's null ordering in reads, keyset pagination, and bounded mutations.

- Resolve attribute tenants through `Ash.ToTenant` and the resource's `parse_attribute` before
  binding the discriminator in bulk updates, edge hooks, and traversal or setting its RLS
  session value. Existing Ash-written discriminator values require no rewrite. For each existing
  RLS-enabled label, drop the `ash_age_tenant_isolation` policy and its old RLS expression index
  in a migration transaction, then call `AshAge.Migration.enable_tenant_rls/2` to use unescaped
  scalar text when comparing the property with the GUC.

- Honor `context.data_layer.repo` and `context.data_layer.timeout` for graph queries,
  mutations, and edge hooks. Changeset and transaction timeouts are passed to Ecto.
  The selected transaction repo handles detection and rollback and receives the Ash
  transaction reason if it defines `on_transaction_begin/1`.

- Dump and load typed graph properties with Ash's storage callbacks, including filter values,
  keys, edge arguments, arrays, and composite types. Existing scalar booleans, integers, floats,
  strings, atoms, enums, case-insensitive strings, decimals, canonical UUIDs, and tagged binary
  values retain their stored representation. Date, time, and datetime use ISO 8601. Temporal
  types with fixed precision use the precision declared by Ash (for example, microsecond
  datetimes include six digits). Vectors, ranges, durations, and functions gain representations
  for values that previously could not be JSON-encoded.
  Arrays follow their item codec. Arrays of binary values now tag each item, and `:term` stores
  the tagged external term bytes. A union stored directly previously contained just its value.
  Unions now store the native discriminator and payload unless configured to store a map with
  an in-band tag. Typed maps, structs,
  embedded resources, and custom types store whatever their declared dump callbacks emit.
  Untyped maps retain their JSON representation.

  Before switching applications, compare the old and new encodings for affected attributes and
  edge properties, including indexed or tenant keys. Stop writers and back up the graph. Read
  affected values through the previous release or from a backup and reconstruct each logical
  value with its declared Ash type. For historical unions whose discriminator was discarded,
  supply it from the original data when the payload is ambiguous. Encode each reconstructed
  value with `AshAge.Type.Cast.serialize_value(value, {type, constraints})`. In the migration
  transaction, pass the encoded value and graph element ID as parameters to the Cypher rewrite.
  For a vertex, use ``MATCH (n:Item) WHERE id(n) = $id SET n.`state` = $value RETURN n``.
  For an edge, use ``MATCH ()-[r:REL]->() WHERE id(r) = $id SET r.`state` = $value RETURN r``.
  Verify exactly one row was rewritten per ID. Rebuild dependent indexes and resume traffic only
  after the new application reads and matches the migrated values.
- Honor Ash attribute `source:` for graph properties, identity indexes, and tenant RLS policies.
  Before upgrading a graph written with a different logical and source name, stop writers, back
  up the graph, and check that the source property is unused on that label. In each affected
  graph and label (including each tenant graph), copy the data and remove the old property.
  For `attribute :title, :string, source: :display_title`:

  ```sql
  SELECT * FROM ag_catalog.cypher('my_graph', $$
    MATCH (n:Item) WHERE n.`title` IS NOT NULL
    SET n.`display_title` = n.`title`
    REMOVE n.`title`
    RETURN count(n)
  $$) AS (updated ag_catalog.agtype);
  ```

  Drop old identity indexes and any RLS policy/index that references the logical property before
  rewriting, in a maintenance transaction with a role able to update all affected rows. For
  identity indexes, use the names from `AshAge.Identity.indexes/2` and regenerate the identity
  migration for every affected graph. For RLS, drop `ash_age_tenant_isolation` on the label and
  its old property index, then apply `AshAge.Migration.enable_tenant_rls/2` for the resource.
  Rebuild those database objects before restoring application traffic. When renaming multiple
  properties that overlap, copy them to unused temporary property names first.

- Honor upsert identities, partial predicates, conflict conditions, and update fields and defaults.
- Support bulk upserts and correlate inserted, updated, and skipped records with their inputs.
- Enforce primary keys and Ash identities with PostgreSQL unique indexes. On existing graphs, run
  `mix ash_age.gen.migration enforce_age_identities --resource MyApp.Entity` and then
  `mix ecto.migrate`. For context multitenancy, pass one `--graph` per existing tenant graph.
- Encode each write parameter document once and prepare all bulk create groups before writing.
- Apply the update query's scope to no-op atomic updates and return matched records when requested.
- Preserve already-loaded fields and relationships when applying a single-record atomic update.
- Return the vertices deleted by the bulk destroy statement, including sorted and limited queries.
- Keep optional edge removal actions successful when no destinations are supplied.
- Corrected the ash_hooks webhooks guide to the ash_hooks API.
- Ignore stored vertex properties for attributes declared in `skip`.
- Keep AGE query parameters and results out of Ecto SQL logs and query telemetry.
- Enforce each edge endpoint's tenant scope on create and delete, and reject cross-graph edges.
- Apply the destination read action, filters, authorization, and sort when loading traversals.
- Reject atomic expressions and filters that require checked casts or structured errors.
- Normalize AGE database failures to value-free Ash errors across reads, writes, traversals, and RLS.

### Security

- **Requires Ash 3.39.0 or later** (EEF-CVE-2026-120299, GHSA-rwmx-99mc-qr2x; Ash 3.24.0 up to
  3.38.0 are affected. EEF-CVE-2026-126333, GHSA-82c8-2w33-xggc, and EEF-CVE-2026-135701,
  GHSA-85xv-49qm-66hh; Ash 3.4.44 up to 3.38.1 are affected) and **DBConnection 2.10.3 or later** (EEF-CVE-2026-133555,
  GHSA-gmmq-fw75-wq46; 1.1.0 up to 2.10.2 are affected). AshAge calls DBConnection directly, so it
  now declares it; a consumer can no longer resolve either vulnerable range through AshAge.
- **Requires Ecto 3.14.3 and Postgrex 0.22.4 or later**, and constrains Decimal to 3.1.2 or later
  and Ymlr to 5.1.6 or later when present: the first releases without a published advisory
  (EEF-CVE-2026-118391; EEF-CVE-2026-32687, EEF-CVE-2026-58225 and EEF-CVE-2026-66838;
  EEF-CVE-2026-97853; EEF-CVE-2026-65636). The previous requirements let a consumer resolve
  affected releases through AshAge's own dependencies.

## [2.2.1] - 2026-10-17

Docs + ecosystem-integration release.

### Added

- **[Race-free upserts with ash_onetime](documentation/idempotent-upserts.md)** —
  a guide to making graph writes exactly-once by pairing ash_age's upsert
  with [ash_onetime](https://hex.pm/packages/ash_onetime)'s
  PostgreSQL-authoritative admission: the unique constraint becomes the
  arbiter AGE lacks. The pattern is pinned by a new integration test
  (`test/integration/onetime_upsert_test.exs`, runs in CI against live AGE)
  that renders ash_onetime's REAL install migration through `Ecto.Migrator`
  and proves all three guarantees: a two-transaction race lands exactly one
  vertex; a replayed key returns the stored response with no new vertex; and
  a rollback after the graph write removes the claim AND the vertex together.
  ash_onetime is a TEST-ONLY dependency of ash_age — never a runtime one;
  the guide documents the `AshOnetime.Transaction` boundary (the composable
  seam — `protect` requires AshPostgres.DataLayer and does not apply to
  ash_age-backed resources).
- **[Graph change events with ash_hooks](documentation/webhooks-with-ash-hooks.md)** —
  a cookbook for announcing/ingesting graph changes via
  [ash_hooks](https://hex.pm/packages/ash_hooks); composes with zero
  integration code, including on edge-carrying actions, with the
  exactly-once combination inbound-ledger + admission keys.

### Fixed

- The README's `.env.example` link is now an absolute repository URL — the
  relative link did not resolve on hexdocs.

## [2.2.0] - 2026-10-17

DX release: a code-generating installer and contributor substrate polish.

### Added

- **`mix ash_age.install` now WRITES the wiring when
  [Igniter](https://hex.pm/packages/igniter) is available** (including via the
  ecosystem entry point `mix igniter.install ash_age`): it creates the
  Postgrex types module (top-level `Postgrex.Types.define/3`, agtype
  registered), configures your Repo's `after_connect:
  {AshAge.Session, :setup, []}` + `types:`, and sets
  `config :ash, default_string_length_count: :codepoints` (the basis ash
  ≥ 3.33 requires). It never guesses: with zero or multiple `*.Repo` modules
  it prints the manual steps instead, and it is idempotent. Without Igniter
  the task remains the print-instructions task — same text, no behavior
  change for non-Igniter users. Verified end-to-end against a scratch host
  app (wiring written, app compiles, rerun writes nothing, no-Repo falls
  back to instructions). Igniter joins as a build-only dependency
  (`only: [:dev, :test]`) — consumers never pull it transitively.
- Igniter route documented as the primary install path in the README.

### Changed

- One test fixture in the suite now uses a suite-local struct instead of
  `Regex` for the no-Jason-encoder case: an Igniter transitive implements
  `Jason.Encoder.Regex`, which made the old fixture environment-dependent.
  Same property asserted, environment-independent fixture.

## [2.1.0] - 2026-10-17

A hardening and truth-in-documentation release, plus the most-requested read
filter. Everything here comes from a full external alignment audit of the 2.0.0
tree (code quality, security posture, capability gaps, docs currency), followed
by an independent two-reviewer adversarial review (Codex + Claude) whose
findings are folded in — every fix below is regression-tested, and the two
suite-level invariants that had no tripwire (the MERGE ban, the search_path
order) now have mutation-proven tests.

### Added

- **String-function filters on reads**: `contains/2`, `string_starts_with/2`,
  `string_ends_with/2` translate to parameterized, backtick-quoted Cypher
  `CONTAINS` / `STARTS WITH` / `ENDS WITH` (case-sensitive — openCypher's
  semantics), composable with `not`/`or`/`and`. `:ci_string` attributes
  (INCLUDING `Ash.Type.NewType` wrappers — resolved through the one type home,
  `Cast.storage_class/2`), `%Ash.CiString{}` values, and column-to-column
  forms all fail closed with `UnsupportedFilter`: Cypher has no
  case-insensitive form, and silently downcasting would return wrong rows.
  The atomic-update translator rejects the same shapes on its direct
  attribute-ref path (ci attributes incl. NewType wrappers, `CiString` values,
  and column-to-column forms); a `:ci_string` attribute wrapped inside ANOTHER
  expression in an atomic is not type-tracked there — avoid ci attributes in
  atomics.
- **`AshAge.Migration.identifier?/1` is public**: the single identifier-shape
  predicate the transformers/verifiers share with the runtime
  `validate_identifier!/1`.
- **CI now tests OTP 27 and 28.** Lint/Compile/Test/Dialyzer run on both
  (Linux only, per policy); previously only OTP 27 was ever exercised.

### Fixed

- **Cypher-keyword attribute names now work on every path** (the 2.0.0
  backtick fix was partial). An attribute or PK named `count`, `label`, `sum`,
  etc. filtered fine but hit an AGE syntax error on: single update/destroy PK
  matching, both upsert branches, bulk-create SET, aggregates, edge endpoint /
  tenant-discriminator / property refs, and traversal PK matching. All
  property refs in the library are now quoted (grep-enumerated: 23 sites,
  zero bare), pinned by a dedicated integration suite against a resource whose
  own PK and attributes are literally `count`/`label`/`sum`.
- **Untranslatable filter expressions fail closed on every query path.**
  `run_query`, `run_aggregate_query`, `destroy_query` and `update_query`
  eagerly validate the data-layer query's `expression` field and return
  `UnsupportedFilter` (inside the op's telemetry span) instead of letting
  `Query.build_where`'s catch-all silently drop the clause and broaden the
  statement. The field is populated by no current Ash path (Ash's tenant
  predicate and bulk filters arrive through `filter/3`, which was already
  fail-closed) — this is defense in depth for hand-built and future-gated
  queries, verified per-callback.
- **`AshAge.with_tenant_rls/4` no longer discards rollback reasons**: a fun
  that calls `repo.rollback/1` now surfaces `{:error, reason}` (matching its
  documented raw-propagation contract, now in the `@spec`) instead of crashing
  with a `MatchError`. Raises still re-raise untouched.
- **Error messages structurally redact raw driver errors.**
  `QueryFailed`, `UpdateFailed` and `CreateFailed` `message/1` share
  `AshAge.Errors.Redaction.safe_inspect/1`: `%Postgrex.Error{}` (bare or in an
  `{:error, _}` tuple), `%Jason.EncodeError{}`, other driver structs, and
  value-bearing maps can no longer inspect their `DETAIL` lines, bytes or
  params into logs — whatever a future caller passes. Pre-redacted binary
  reasons render unchanged.
- **Edge tenant scoping parses EACH endpoint with its own resource's
  `parse_attribute`** (the source's parse for `a.<attr>`, the destination's
  for `b.<attr>`, as separate `$tenant`/`$dst_tenant` params): under differing
  parse functions a single shared value could bind the destination predicate
  to a DIFFERENT tenant's rows. A nil tenant (a `global? true`/tenantless
  action) is no longer parsed — matching Ash's own handling — so a custom
  parse function cannot crash on it.
- **A bulk UPSERT fails closed** with a value-free `CreateFailed` instead of
  silently treating the batch as plain creates (AGE has no unique constraint
  to upsert against — duplicate rows with no error). Upsert per record;
  single-record upserts are unchanged.
- **A mixed-tenant `:context` bulk batch fails closed** with a value-free
  `CreateFailed` instead of silently writing every row to the first
  changeset's tenant graph.
- **The getting-started notebook runs under ash ≥ 3.33**: its `Mix.install`
  cell now sets `config: [ash: [default_string_length_count: :codepoints]]`
  (the basis ash_age itself compiles against). The CI notebook job resolves
  dependencies fresh from Hex, so without it every run raised
  `Spark.Error.DslError`.

### Security

- Bump `ash` to 3.36.1 — clears `EEF-CVE-2026-101028` (`Ash.count`/`Ash.exists`
  /`Ash.aggregate` skip related resources' read policies in filters; fixed
  3.34.6) and `EEF-CVE-2026-94201` (`unsafe_to_atom?` filter handling can
  exhaust the BEAM atom table; fixed 3.34.3). The `mix.exs` requirement stays
  `~> 3.11`; **consumers should resolve ash ≥ 3.34.6 in their own locks**.
- New mutation-proven invariant tests for the two security rules that had no
  tripwire: no executed statement ever contains `MERGE` (telemetry-captured
  SQL across the CRUD/bulk surface, including statements built inline inside
  callbacks), and pool connections carry `search_path` with `public` FIRST
  (the `ag_catalog.schema_migrations` shadowing guard).

### Changed

- The vestigial `can?(_, {:filter_operator, _})` clauses were REMOVED
  (`{:filter_expr, struct}` is the real gate; ash 3.33 and 3.36 never query
  `{:filter_operator, _}` — verified by grep of `deps/ash`). If a third-party
  integration called `data_layer_can?` with that shape directly, it now gets
  `false`.
- `mix.lock` only before this release: dependency locks recorded here
  (ash 3.33.11 / decimal 3.2.0 security bumps) shipped to consumers through
  their own resolution; this entry records the audit trail.

### Documentation

- The data-layer moduledoc and generated DSL reference now tell the truth
  about capabilities: upsert, aggregates, `destroy_query`, atomic updates and
  keyset pagination are documented as supported (they were implemented in
  2.0.0/1.0.0 while the docs said the opposite); `usage-rules.md` (shipped in
  the Hex package) received the same corrections plus coverage of 2.0.0's
  atomic updates and the query-set-tenant breaking edge.

## [2.0.0] - 2026-08-12

A major release: atomic-aware updates (the headline), plus the breaking edges
the new dispatch path introduces. Existing 1.x builds are unaffected until you
upgrade; see **Upgrading from 1.x** below.

### Added

- **Atomic-aware updates.** `Ash.Expr`-based atomic updates now translate to
  Cypher and run as single statements instead of falling back to per-record
  read-modify-write.
  - `AshAge.Cypher.Expr` (`Expr.translate/2`) translates an Ash.Expr AST into a
    Cypher expression + positional params: arithmetic (`+ - * /` with
    precedence parenthesization), comparisons (`= <> > < >= <= IN IS [NOT]
    NULL`), boolean (`AND/OR/NOT`), control (`Function.If → CASE WHEN`), string
    (`toLower/trim/STARTS|ENDS WITH/CONTAINS`, `Basic.Concat → +`). Refs are
    backtick-quoted + identifier-validated; literals use collision-free `$pN`.
    Unsupported nodes fail closed as `UnsupportedExpression`.
  - `update_query/4` (`can?(:update_query)`, `:expr_error`, `:action_select`,
    `{:atomic, :update}`): single-record `Ash.update/2` carrying atomics and
    `Ash.bulk_update` route here. LIMIT/SKIP honored via a `WITH n` pass-through
    (verified valid AGE 1.6.0 Cypher).
  - `update_many/3` (`can?(:update_many)`): `Ash.update_many` (distinct changes
    per record) dispatches here. Re-groups by `{atomics, filter, attributes}`,
    synthesizes a per-group query carrying the group's filter + the `:attribute`
    tenant discriminator (built from `opts[:tenant]`, run through the resource's
    `multitenancy_parse_attribute`) + a PK scope, then delegates to the
    `update_query` machinery. Single-attr PK → `n.`pk` IN $pks`; composite PK →
    OR-disjunction (AGE has no row-valued IN). Fails closed on a blank tenant.
- **Telemetry**: `:update_query` and `:update_many` span ops join the
  `[:ash_age, <op>, :start|:stop|:exception]` list, with a new value-free
  `:atomic?` metadata flag (true when the SET carried an expr-based atomic).
- Aggregates: `count`/`sum`/`avg`/`min`/`max`/`exists` over a resource's own
  records (no relationship path), with optional per-aggregate sub-filters. AGE
  ships these natively; `first`/`list`/`custom` and relationship-pathed aggregates
  remain unsupported. Aggregates honor RLS (`with_rls`) and `:attribute`
  multitenancy, ignore query `limit`/`offset`/`sort` (full filtered set), and the
  result map is atom-keyed by aggregate name. `min`/`max`/`sum`/`avg` over a
  binary-storage field are rejected (the `$age64$` base64 wire form isn't
  byte-order-preserving).

- Upsert (`can?(:upsert)`) via a non-MERGE two-statement path: an existence MATCH
  on the identity, then a CREATE branch (absent) or a SET branch (present). AGE
  enforces no PK uniqueness and MERGE is banned, so this provides create-or-update
  by a declared identity without MERGE. The cross-tenant match comes from Ash's
  `identity_fields` (which prepends the multitenancy attribute for per-tenant
  identities and excludes it for `all_tenants?` global identities). Not atomic
  across concurrent upserts of the same identity (inherent AGE constraint);
  documented.

- Bulk destroy by query (`can?(:destroy_query)`): `Ash.bulk_destroy/3` against a
  query runs as a single `MATCH ... WHERE <translated filter> DETACH DELETE n`
  instead of N per-record destroys, honoring the query's `limit`/`offset`. The
  WHERE matches the read path — including the tenant predicate for `:attribute`
  multitenancy.

- **Keyset pagination** is now documented as supported (it already worked at
  runtime via Ash's sort+filter rewrite — `AshAge.DataLayer` does not declare
  `can?(:keyset)`, so Ash rewrites `page: [after: <keyset>]` into a compound
  parameterized filter expression). Prefer keyset over offset for large result
  sets. Backed by `test/integration/keyset_pagination_test.exs`.

### Security

- Bump `ash` to 3.31.2 — clears `EEF-CVE-2026-69659` (memory exhaustion via
  unbounded deserialization of keyset pagination cursors in `Ash.Page.Keyset`)
  and `EEF-CVE-2026-70395` (predicate injection in `manage_relationship`
  belongs_to lookup disclosing secret lookup keys), both fixed upstream in
  ash 3.31.1.
- Bump `postgrex` to 0.22.4 — clears `EEF-CVE-2026-58225` (SQL injection via
  unescaped dollar-quote in `Postgrex.Notifications` reconnect replay) and
  `EEF-CVE-2026-66838` (SQL injection via the `:comment` option in
  `Postgrex.stream/4`).

### ⚠ Changed (breaking — the major bump)

These are consequences of advertising `:update_query` + `:expr_error` so atomic
updates can dispatch. Existing 1.x code that hits one of these edges needs the
noted adjustment; code that doesn't is unaffected.

- **`Ash.bulk_destroy/3` (and `bulk_update/3`) with a query now require the
  tenant on the QUERY** (`Ash.Query.set_tenant/2`), not just via the `tenant:`
  option. Ash's atomic-bulk dispatch (`do_atomic_destroy` / `do_atomic_update`)
  reads `query.tenant`; the stream/per-record path tolerated `tenant:` via opts,
  the atomic path does not. A pre-validated query
  (`Resource |> Ash.Query.for_read(:read) |> ...`) passed `tenant:` via opts now
  needs `|> Ash.Query.set_tenant(tenant)`. (Per the Ash bulk-op contract; this is
  the same constraint every `:update_query`/`:destroy_query`-capable data layer
  has.)
- **WHERE-clause and SET property refs are now backtick-quoted**
  (`` n.`attr` `` instead of `n.attr`). Fixes a syntax error when filtering or
  setting a Cypher-keyword-named attribute (`count`, `label`, …). Backtick-
  quoting a non-keyword name is a no-op at the AGE level, so results are
  unchanged; only the generated Cypher string shape changes.
- **Single-record updates on a duplicate-PK-in-graph row now fail closed via
  `update_query/4`** (`UpdateFailed` "matched N rows for one primary key")
  instead of via the per-record `decode_update_result` guard. AGE enforces no PK
  uniqueness; the rerouted path detects the anomaly at the same point.

### Known issue (Ash upstream)

- `Ash.update_many/4` without `return_records?: true` raises `BadBooleanError`
  in Ash 3.31.2 (`update_many.ex:162` uses strict `or` over a nil
  `opts[:return_records?]`). Affects all `update_many`-capable data layers, not
  ash_age. Workaround: pass `return_records?: true`.

### Known limitations (atomic-expr edge cases, follow-up)

Identified by the cross-vendor closeout; each needs attribute-type threading
through the translator or AGE-verified semantics, deferred to a follow-up:

- **`type(expr, :type)` casts are dropped** in the translator (AGE is dynamically
  typed — there is no general cast function in Cypher, so the cast is treated as
  a no-op). A user-authored cast that changes comparison semantics (e.g.
  `type(1, :string)` vs a stored string) diverges silently. The Ash-generated
  `allow_nil?` wrapper cast is unaffected. Inherent AGE limitation (no cast fn).
- **Atomic-update atomic validations** (e.g. `validate compare(...)`) now fail
  closed instead of corrupting (see Fixed), which means a changeset carrying such
  a validation is not translated to an atomic write. Run those updates per-record
  (the validation fires in Elixir there) — AGE's SET expression cannot raise, so
  atomic-side validation enforcement is inherently impossible until AGE adds one.

### Changed

- Dependency bumps: `ash` 3.29.3 → 3.31.2, `postgrex` 0.22.2 → 0.22.4,
  `ecto` 3.14.0 → 3.14.1, `credo` 1.7.16 → 1.7.19 (dev), `ex_doc` 0.40.1 →
  0.40.3 (dev), plus transitive resolutions (`ymlr`, `reactor`, `splode`,
  `db_connection`, `makeup_erlang`, others). No `mix.exs` version bounds were
  widened. Supersedes dependabot PRs #26–#30, whose own proposed targets
  (`ash` 3.31.0, `postgrex` 0.22.3) were themselves affected by the advisories
  above and could not clear the `mix hex.audit` CI gate.

### Fixed

- **Atomic-validation bypass (closeout, blocking).** The expr translator turned
  `Ash.Query.Function.Error{}` into literal `null`; an atomic validation
  (`validate compare(...)`, etc. — which Ash expands to
  `if violation, do: error(...), else: ref(attr)`) would write `null` and succeed
  on a violation. `Error` now fails closed (`UnsupportedExpression`); the
  `allow_nil?` wrapper still strips correctly. AGE cannot raise in a SET
  expression, so atomic validations must run per-record (documented limitation).
- **`update_many` silently dropped untranslatable changeset filters (closeout,
  blocking).** The synthesized query put `changeset.filter` into `query.expression`,
  whose translation `build_where` swallows on error — a filter with an unsupported
  operator (optimistic-lock, ref-to-ref policy filter, fragment) was dropped and
  the SET fell back to PK+tenant scope, updating rows the filter excluded. The
  filter is now translated eagerly and fail-closed before any write.
- **Policy-authorized atomic updates hard-errored.** Advertising `:expr_error`
  flipped the single-record/bulk reroute to `authorize_changeset_with: :error`,
  which attaches Ash.Policy's `if policy_filter do true else error(...) end` to
  the query; the filter translator had no `If` clause and rejected it. The wrapper
  is now stripped to the policy condition (in a WHERE, "authorized if filter
  holds" IS the filter). End-to-end proven against a real `Ash.Policy.Authorizer`
  filter-producing policy (the policy filter gates the update — only authorized
  rows are touched); `:simple_sat` is now a dev/test dep so the suite can exercise
  Ash.Policy (host apps bring their own SAT solver).
- **`$paramN` / SET-attribute name collision (silent wrong-write).** A filter/PK/
  tenant `$paramN` ref could share its name with a SET attribute literally named
  `param<N>`, binding one value to both the WHERE and the SET. Every attribute
  name is now reserved (`reserve_attr_params`) before scoping-param allocation —
  in `filter/3` (covers `update_query`/reads) and `update_many_group` (covers the
  synthesized query) — so `$paramN` allocations skip attr names; the seeds are
  dropped from WHERE params so the real SET values win. Tamper-proven (disabling
  the reservation turns the tripwire red).
- **No-op `update_many` reported existing records as stale.** A no-op group (no
  atomics AND no attrs) returned `:ok` with no records, so Ash classified every
  input as stale. It now runs a scoped READ (filter + tenant + PK gate it) and
  returns the matched records unchanged — excluded/missing inputs go stale
  correctly, matching records do not. (An earlier short-circuit returned the
  inputs directly and bypassed `changeset.filter`; reverted.)
- **Atomic-expr equality/IN against a binary-storage attribute** never matched:
  the literal was stored raw instead of `$age64$`-tagged. Eq/NotEq/In now
  serialize the literal operand with the Ref's attr type (binary → tagged, same
  encoder the read path uses).
- **Duplicate-PK-in-graph anomaly** (AGE enforces no PK uniqueness) is now
  handled consistently: single-record updates fail closed (Ash's per-record
  wrapper requires exactly one record); the bulk write + no-op read paths dedup
  by primary key (one record per input PK — returning all would multi-fire
  Ash's after-action/notification hooks). Same-tenant only; the tenant
  discriminator prevents any cross-tenant effect.
- **Sorted+limited bulk updates picked arbitrary rows.** `update_cypher`/`delete_cypher`
  applied SKIP/LIMIT without the query's sort clauses. `ORDER BY` is now emitted
  before SKIP/LIMIT when a sort is present. Sort fields are backtick-quoted
  the field name is backtick-quoted, and any `:desc*` direction (`:desc_nils_first`/`_last`) maps to
  DESC — AGE has no NULLS FIRST/LAST syntax, so the prior `:desc`-only check
  selected the reversed slice, and a bare keyword field collided with the
  `count()` aggregate.
- `update_many` blank-tenant guard over-rejected `global? true` `:attribute`
  resources; it now consults `multitenancy_global?/1` (a nil tenant is allowed for
  global resources). `scope_to_tenant` now gates the discriminator on TENANT
  PRESENCE (matching Ash's `handle_attribute_multitenancy`), not on `global?` —
  a global resource WITH a tenant still gets the discriminator (an earlier
  revision skipped it for all global resources, a cross-tenant write on a
  duplicate-PK row).
- The catch-all `node_label` leaked the bare unsupported value into
  `UnsupportedExpression.node` (whose message inspects it); it now carries a
  structural `:value` atom, never the value.
- WHERE-clause filter translation emitted bare `n.<attr>` for every comparison /
  IN / IS NULL clause; for a Cypher-keyword attribute name (`count`, `label`, …)
  the bare form collided with the `count()` aggregate and AGE rejected the query
  with a syntax error. Property refs are now backtick-quoted via a `prop_ref/1`
  helper, mirroring the SET-side expr translator. Pre-existing — affected the
  read path too.
- The getting-started notebook now re-runs cleanly against a persistent
  database. Its graph-setup ran a versioned Ecto migration (a no-op once
  recorded) while the demo cells created `Alice`/`Bob` unconditionally, so
  seed data accumulated across runs and the single-element match
  (`{:ok, [only_alice]}`) failed on the second run. Each setup now tears the
  graph down before creating it (`Ecto.Migrator.down/4`, `:already_down` on a
  pristine DB), so the notebook is idempotent. CI is unaffected (fresh
  container per job).

## [1.0.1] - 2026-07-03

### Added

- Getting-started [Livebook](https://livebook.dev) guide (`notebooks/getting_started.livemd`),
  rendered in the docs and executed against Apache AGE in CI.

## [1.0.0] - 2026-07-03

The first stable release. A large, mostly **additive** expansion over `0.2.x`:
multitenancy (`:attribute` and `:context`),
graph edges, bounded traversal, DB-enforced RLS, sensitive-data classification,
raw Cypher, bulk create, and composite primary keys. Existing `0.2.x` builds are
unaffected until you upgrade.

### Upgrading from 0.2.x

A few behavior changes to check before upgrading (the rest is new capability):

- **`update`/`destroy` on a missing or filter-excluded row now return
  `Ash.Error.Changes.StaleRecord`** (previously `Ash.Error.Query.NotFound`;
  `destroy` previously returned `:ok` on a no-match). Update any code that
  pattern-matches on the old error.
- **`update`/`destroy` now honor `changeset.filter`** — mutations are scoped by
  the tenant/policy filter Ash attaches, not matched by primary key alone. This
  closes a cross-tenant write/delete gap; behavior changes only if you relied on
  the previous unscoped matching.
- **`AshAge.DataLayer.Info.attribute_types/1` now returns `{type, constraints}`
  tuples** (was bare types). Only affects code calling that introspection helper
  directly.
- **New compile-time checks** reject a primary key listed in `age skip` and a
  binary-typed multitenancy discriminator — both were already silently broken
  (perpetual `StaleRecord` / inconsistent scoping).

Binary attribute storage (`$age64$`), range/sort rejection on binary storage,
and sensitive classification are new and do not affect existing non-binary
resources.

### Added

- **Sensitive classification (S7).** `age do sensitive [:attrs] end` +
  `AshAge.DataLayer.Info.sensitive/1`: fail-closed compile-time verifier
  (`ValidateSensitive`) — each sensitive attribute must be binary-storage-typed
  (app-side-encrypted bytes) or skipped; the multitenancy discriminator cannot be
  sensitive; sensitive-named edge properties require binary-storage-typed declared
  arguments (verified again at runtime on the edge write path). Spark surfaces
  verifier errors as compiler diagnostics; build with `--warnings-as-errors`
  to make them blocking.
- `ValidateSkip` verifier: a primary-key attribute in `age skip` is now a verifier
  error (previously: every update/destroy silently returned StaleRecord).
- usage-rules/README "Sensitive Data" guidance: searchable-vs-encrypted,
  erasure/crypto-shred, AshPaperTrail, plaintext-discriminator rationale.
- **DB-enforced RLS (S6).** Opt-in `:attribute`-only PostgreSQL Row-Level Security,
  a defense-in-depth read-confidentiality backstop beneath Ash's app-layer tenant
  filter:
  ```elixir
  age do
    graph :my_graph
    repo MyApp.Repo
    rls_guc "ash_age.tenant_id"
  end
  ```
  - `AshAge.DataLayer.Info.rls_guc/1` reads the DSL option; a compile-time verifier
    (`AshAge.DataLayer.Verifiers.ValidateMultitenancyAttr`) requires `:attribute`
    multitenancy and rejects `global? true` (a global read sets no GUC, so RLS would
    hide every row).
  - `AshAge.Migration.enable_tenant_rls/2` (resource-derived) and `/5` (explicit
    graph/label/tenant-property/GUC) emit `ENABLE`/`FORCE ROW LEVEL SECURITY`, a
    functional btree index on the tenant discriminator, and a fail-closed expression
    policy over `properties` (`current_setting(guc, true) <> '' AND <discriminator> =
    current_setting(guc, true)`) — **never** a `GENERATED ALWAYS ... STORED` column.
  - All five CRUD callbacks (`read`, `create`, `update`, `destroy`, `bulk_create`)
    and traversal (`AshAge.ManualRelationships.Traverse`) route through a new
    `with_rls/4` wrapper: off (no `rls_guc`) is a no-op; on, it `set_config`s the GUC
    inside `repo.transaction` (pinning one connection) before running the operation,
    and fails closed with `:rls_tenant_required` on a blank/nil tenant before any
    query runs. `unwrap_rls/2` normalizes the result back to the data-layer contract.
    A new `rls?` key joins the value-free telemetry metadata allowlist.
  - `AshAge.with_tenant_rls/4` — the auditable way to tenant-scope raw
    `AshAge.cypher/5` calls: runs `fun` inside a transaction with the GUC
    `set_config`'d on the same pinned connection.
  - `mix ash_age.verify --resource MyApp.Doc` detects RLS drift (RLS not enabled,
    or a policy that doesn't reference both the tenant property and the GUC) and now
    **exits non-zero** on any failing check (previously always exited 0).
  - **Three load-bearing AGE constraints this design is built around** (each
    verified live against `apache/age:release_PG16_1.6.0`):
    1. A `GENERATED ALWAYS ... STORED` column on an AGE label table **segfaults
       every `cypher()` write** (signal 11, crash + recovery) — the RLS predicate
       must be a live expression over `properties`, never a generated column.
    2. AGE `cypher()` **CREATE bypasses `WITH CHECK`** — a cross-tenant INSERT is
       **not** RLS-denied at the database. RLS is read/target-side only; the
       `:attribute` app-layer force-set (Ash core) remains the actual write
       barrier.
    3. RLS (including `FORCE ROW LEVEL SECURITY`) is **silently skipped for
       superusers and roles with `BYPASSRLS`** — the application's DB role must be
       a non-superuser without `BYPASSRLS`, or the policy never applies with no
       error signal.
  - For `:attribute` resources, RLS's row-scoping is redundant to (jointly enforced
    with) Ash's own tenant WHERE filter — RLS's distinct value is the DB-enforced
    read-confidentiality backstop beneath the app layer, not a replacement for it.
- **Traversal (S5).** `AshAge.ManualRelationships.Traverse` — bounded variable-length
  graph traversal exposed as an Ash manual relationship:
  ```elixir
  has_many :descendants, MyApp.Node do
    manual {AshAge.ManualRelationships.Traverse,
            edge_label: :LINK, direction: :outgoing, min_depth: 1, max_depth: 3}
  end
  ```
  - Returns a source-primary-key-keyed map of materialized destination records,
    **deduped per source** (in Elixir, by destination PK — no SQL `DISTINCT`, so
    `row_count` telemetry stays a genuine pre-dedup fan-out signal) and
    **cardinality-aware** (`has_one` → one record, `has_many` → list).
  - All three directions — `:outgoing`, `:incoming`, and undirected `:both`.
  - `max_depth` is **required** and bounded (integer `>= 1`); an unbounded `*` is
    forbidden. `min_depth` defaults to `1`. Both single and composite primary keys
    on source and destination are supported.
  - **Fail-closed tenancy.** `:context` resolves the per-tenant graph (nil/blank
    tenant fails closed); `:attribute` scopes **every node on the path** to
    `$tenant` via a **fixed-length UNION expansion** — one basic `MATCH` branch per
    length in `min_depth..max_depth`, each node AND-scoped to the discriminator,
    `UNION ALL`-joined. (This AGE build's Cypher parser rejects the
    `ALL(n IN nodes(p) WHERE …)` per-hop predicate, so the UNION expansion is the
    shipped mechanism — see probes below.)
  - Emits a value-free `:traverse` telemetry span with `destination_count`
    (post-dedup), `row_count` (pre-dedup fan-out), `depth` (`max_depth`),
    `direction`, and `result`.
- **Raw Cypher (S5).** `AshAge.cypher(repo, graph, cypher, params \\ %{}, return_types)`
  — a parameterized escape hatch for queries the Ash DSL cannot express:
  ```elixir
  AshAge.cypher(MyApp.Repo, "my_graph",
    "MATCH (n:Person)-[:KNOWS*1..2]->(m) WHERE n.id = $id RETURN m",
    %{"id" => person_id}, [{:m, :agtype}])
  #=> {:ok, [%{m: %AshAge.Type.Vertex{...}}, ...]}
  ```
  - Values reach AGE **only as `$` parameters**; the `graph` name is
    `validate_identifier!`-checked and a `$$` break-out in the body is rejected.
  - Returns `{:ok, [%{column_atom => decoded}]}` (each cell a
    `%AshAge.Type.Vertex{}` / `Edge{}` / `Path{}` or a scalar) or
    `{:error, %AshAge.Errors.QueryFailed{}}`.
  - **Decode boundary:** a bare agtype aggregate (`collect(n)`, `{k: v}`) is returned
    as its **raw agtype string** — aggregate decoding is out of scope; use `UNWIND`.
  - **Tenancy is explicit:** the `graph` you pass IS the isolation boundary;
    `cypher/5` opens no transaction of its own (wrap in your own tenant-GUC
    transaction for RLS defense-in-depth).
  - Emits a value-free `:cypher` telemetry span with `row_count` and `result`; `:depth`
    was added to the telemetry value-free metadata allowlist this slice.
- Feasibility probes verifying AGE 1.6.0 behavior this slice depends on:
  `UNWIND` + variable-length `MATCH` (P-S5a = supported); a bound path variable with
  `ALL(n IN nodes(p) WHERE …)` (P-S5b = **rejected** by this AGE build); the
  fixed-length `UNION ALL` expansion as its equivalent (P-S5b-UNION = supported);
  and `IN $param` list binds (P-S5c = supported).
- **Data-layer telemetry.** Every operation emits a `:telemetry.span` — `[:ash_age, :read | :create | :bulk_create | :update | :destroy | :create_edge | :destroy_edge, :start | :stop | :exception]`:
  - Metadata is **value-free** — schema identifiers, counts, booleans, and DSL enums only (`resource`, `multitenancy`, `tenant?`, `stale?`, `properties?`, `direction`, `row_count`, `batch_size`, `group_count`, `destination_count`, `result`). Never a PK/property value, error reason, Cypher/filter string, or the tenant-derived graph name.
  - `AshAge.Telemetry` (a new dependency-free module) owns the metadata allowlist and raises on any off-allowlist key — the single enforcement point for the value-free contract.
  - `:exception` fires only on a programmer/config error (e.g. an undeclared `edge:`); DB errors are returned as redacted `{:error, _}` tuples and surface as `:stop` with `result: :error`.
  - `:telemetry` is now a declared runtime dependency (already resolved transitively via `ash`/`ecto`).
- **Edge CRUD (S4).** Two Ash `Resource.Change` modules for creating and destroying graph edges:
  - `AshAge.Changes.CreateEdge` — creates edges via `change {AshAge.Changes.CreateEdge, edge: :name, to: :arg}`, parameterized endpoint matching, optional edge properties (values from same-named action arguments, type-serialized as vertex attributes), atomic write inside the action's transaction (0-row match or DB error rolls the vertex back). Tenant-isolated: `:context` edges are same-graph fail-closed; `:attribute` edges scope both endpoints by the tenant discriminator.
  - `AshAge.Changes.DestroyEdge` — destroys edges symmetrically, returning `Ash.Error.Changes.StaleRecord` on 0-row match (already gone or out of scope).
  - Edge `properties` DSL option — a list of property keys, values sourced from same-named action arguments (declared argument type governs serialization: binary → `$age64$`-tagged base64, DateTime/Date → ISO8601). Unset properties are sparse (not written as null).
  - `:both` direction — stored as `:outgoing`, readable via undirected Cypher match from either endpoint (contract for S5 traversal, pinned by integration test).
  - Constraint: edge destinations must have a **single-attribute primary key**.
  - Edge-label auto-creation: AGE auto-creates edge labels on first `CREATE` (verified live by probe P4); no provisioning required. Edge labels are provisioned like vertex labels: via `create_edge_label/2` in migrations or `:elabels` in `provision_tenant/3`.
- **Bulk create (S4).** `can?(:bulk_create)` is now `true`. `Ash.bulk_create` emits `UNWIND $rows AS row CREATE (n:Label) SET n.key = row.key … RETURN n` per key-set group:
  - Key-set grouping — rows are grouped by which attributes are present, so a row with an optional attribute missing is NOT null-filled to match other rows. Each group's `UNWIND` emits SET clauses for exactly that group's keys, preserving single-create's sparse stored shape.
  - Order-preserving — with `return_records?: true` records come back mapped to input changesets via `bulk_create_index`; positional order matches input.
  - Binary/date round-trip — values serialize identically to single-create (`$age64$`/ISO8601) and survive nested in the `$rows` parameter.
  - Atomic-per-batch — one `UNWIND` statement, so any row's DB error fails the whole batch (`{:error, …}`, not `:partial_success`). On `transaction: :batch` (default, Ash wraps the batch), a later-group failure rolls back earlier groups; on `transaction: false` partial writes are possible (same contract single-create and AshPostgres carry). `:context` batches with a nil tenant fail closed.
- **Multitenancy (S3).** Both Ash multitenancy strategies are now supported
  (`can?(:multitenancy) → true`):
  - **`:attribute`** — works through Ash core (reads inject a tenant filter,
    writes force-change the tenant). ash_age adds a fail-closed compile
    **verifier** (`AshAge.DataLayer.Verifiers.ValidateMultitenancyAttr`): the
    multitenancy attribute must not appear in `age do skip [...]`, or the tenant
    discriminator would never be written and the core-injected filter would
    silently match nothing.
  - **`:context` — graph-per-tenant** physical isolation. `set_tenant/3` resolves
    a per-tenant AGE graph and threads it through reads; writes resolve it from
    the changeset tenant and **fail closed** on a missing tenant (there is no
    global graph). The graph name comes from a collision-free encoder
    (`AshAge.Multitenancy.graph_name/2`): identifier-clean tenants (ULID,
    integer, slug) pass through as `t_<tenant>`; others (e.g. a UUID) are
    base32-encoded as `g<...>`. The two prefixes are disjoint, so distinct
    tenants never collide. Overridable per resource via a `tenant_graph` MFA in
    the `age` DSL block. Tenants longer than the 63-byte identifier limit fail
    closed with a value-free error (use `tenant_graph`).
  - `AshAge.tenant_graph/2` — public helper so a host derives the same graph name
    query time uses.
  - `AshAge.Migration.provision_tenant/3` — idempotent, runtime-safe (and
    migration-safe) helper the host app calls to create a tenant's graph +
    labels. Every graph/label is validated as an AGE identifier before use.
  - A missing tenant graph fails **closed**: a query against an unprovisioned
    `:context` graph surfaces a redacted database error, never silent empty
    results.
- Live-AGE integration-test harness: a test `Ecto.Repo`, a Postgrex agtype types
  module, `AshAge.TestDomain`, and `AshAge.DataCase` (Ecto SQL Sandbox + AGE
  session with a `with_graph/3` helper). Integration tests are tagged
  `:integration` and run only when `AGE_DATABASE_URL` is set; the pure-unit suite
  still runs with no database.
- Feasibility probes verifying AGE 1.6.0 behavior later work depends on: bulk
  `UNWIND … SET n.k = row.k` (supported), parameterized `MATCH (a),(b) … CREATE
  (a)-[:REL]->(b)` (supported), and that `ag_catalog.cypher()` honors `FORCE`
  row-level security under a non-superuser role with a GUC-keyed policy
  (supported — confirms DB-enforced tenant isolation on AGE is viable).
- CI pins the Apache AGE service image by digest (`release_PG16_1.6.0`, AGE 1.6.0
  / PostgreSQL 16) and runs the integration lane against it.
- Unit test coverage for the previously untested query-building path:
  `AshAge.Cypher.Parameterized`, `AshAge.Query`, `AshAge.Query.Filter`,
  `AshAge.Type.Agtype`, `AshAge.Type.Cast`, and `AshAge.DataLayer.set_clauses/1`
  (47 new tests, no database required).
- `AshAge.DataLayer` declares `can?(_, :composite_primary_key) == true`, so
  resources with a composite primary key now compile and CRUD correctly.

### Fixed

- **Sensitive data / binary-storage fixes (S7).** Filter `eq`/`not_eq`/`in`,
  primary-key match (update/destroy), traversal ids, and edge endpoint params now
  encode binary-storage values to the stored `$age64$` wire form — equality search
  on encrypted (binary) attributes and binary primary keys previously never matched
  (or raised `Jason.EncodeError`).
- Non-JSON-encodable values (raw bytes nested in `:map`/`:list`, or a struct with no
  `Jason.Encoder` impl nested in a param) now fail closed with a value-free error
  naming the attribute; previously `Jason.EncodeError`/`Protocol.UndefinedError`
  leaked the raw bytes or inspected value into the exception message.
- `StaleRecord` errors no longer carry primary-key/endpoint values in their `filter`
  (Ash inspects it into log messages); the filter keeps field names and replaces each
  value with `"<redacted>"`.
- An update whose primary-key `WHERE` matches more than one row (duplicate-keyed
  vertices are creatable outside Ash — AGE enforces no PK uniqueness) now fails closed
  with a value-free `UpdateFailed` instead of raising `FunctionClauseError` across the
  data-layer callback boundary.
- Attribute-to-attribute filter comparisons (`attr1 == attr2`, and a `Ref` nested in an
  `in` list) now return `UnsupportedFilter` instead of binding the `Ref` struct as a
  parameter and surfacing downstream as a misleading "not JSON-encodable" error.
- `Ash.Type.NewType` wrappers over date/datetime types now coerce stored ISO8601
  values back to `%Date{}`/`%DateTime{}`/`%NaiveDateTime{}` on read (previously the
  raw string was returned, silently breaking traversal key-matching for wrapped date
  primary keys). Coercion dispatches on the resolved Ash STORAGE class
  (`AshAge.Type.Cast.storage_class/2`), the same resolution the binary predicate uses.
- Attribute constraints now reach every wire path (encoder, decode gate, filter cast,
  edge property guard) — a custom type whose `storage_type/1` depends on instance
  constraints can no longer pass the sensitive-classification verifier yet store
  untagged.
- **`:attribute` traversal scopes off the source strategy too (S5 closeout).**
  `AshAge.ManualRelationships.Traverse` now applies per-node tenant scoping when
  **either** the source or the destination resource is `:attribute`-multitenant.
  Previously it keyed only on the destination, so a source-`:attribute` /
  non-`:attribute`-destination traversal ran an **unscoped** query against the
  shared multi-tenant graph (fail-open); it is now fail-closed on that config too.
- **Date/DateTime source primary keys associate correctly in traversal (S5
  closeout).** The traversal F3 source key now coerces the decoded agtype scalar
  to the source attribute type (via `AshAge.Type.Cast.coerce_value/2`), so a
  `:date`/`:utc_datetime`/`:naive_datetime` primary key (stored as an ISO8601
  string, held as a struct in the record) matches Ash's manual-result lookup.
  Previously the raw string key never matched and the source was **silently
  dropped** (returned `[]`/`nil`). UUID/integer/string PKs were unaffected.
- **`In` filter handles Ash's `MapSet` right side (S5).** `AshAge.Query.Filter`
  now normalizes the `MapSet` that `Ash.Query.Operator.In` stores as its right side
  to a list before emitting `n.attr IN $param`, so `filter(x in ^list)` — and nested
  loads that flow through traversal — work. Previously the `MapSet` shape fell through
  to `{:error, UnsupportedFilter}`.
- **`AshAge.Type.Path` decodes AGE's inline-tagged path wire format (S5).** A
  `::path` body is an array of individually `::vertex`/`::edge`-tagged agtype
  elements, not plain JSON; the decoder now splits at top-level commas
  (depth- and string-literal-aware) and recursively decodes each element.
  Previously it fed the body to `Jason.decode!` and raised `Jason.DecodeError`
  (first exercised by `cypher/5` returning a path, `RETURN p`).
- `AshAge.DataLayer.update/2` no longer risks a parameter collision when a resource
  has an attribute literally named `match_id`; the internal match parameter now uses
  a name guaranteed not to clash with a changed attribute.
- Setup docs no longer show a Postgrex types snippet that fails to compile:
  `Postgrex.Types.define/3` defines the module itself, so it is now called at the
  top level (a `defmodule` wrapper of the same name raises "cannot define module …
  currently being defined"). The `mix ash_age.install` output also referenced a
  non-existent `AshAge.Type.Agtype.Extension`; the correct module is
  `AshAge.Postgrex.AgtypeExtension`. Fixed in the install task, the `AshAge`
  moduledoc, and the README.
- `AshAge.DataLayer.update/2` and `destroy/2` derive their match predicate from
  `Ash.Resource.Info.primary_key/1`, so resources with a composite primary key or
  a single non-`:id` primary key match the correct rows. Both previously hardcoded
  `WHERE n.id = $…`, silently matching the wrong rows or nothing.
- `:binary` attributes (including AshCloak-encrypted fields) no longer crash
  `Jason.encode!` on create/update. Binary values are stored in a self-identifying
  wire format (`"$age64$" <> base64(value)`) and decoded back on read; plaintext
  strings are untouched. The `$age64$` tag makes decoding deterministic — a value
  ash_age did not encode (legacy or out-of-band data) is returned verbatim, never
  guess-decoded, even if it is syntactically valid base64.

### Changed

- **Binary-storage behavior changes (S7).** Range filters (`>`, `<`, `>=`, `<=`) on
  binary-storage attributes return `UnsupportedFilter` (previously compared the
  tagged-base64 stored form — silently wrong results). Sort on binary storage is
  rejected at query build (`can?({:sort, :binary})` is false).
- Stored binary values not written by ash_age (untagged/legacy/external) are readable
  verbatim but no longer matchable through Ash filters or mutations (read-only grace):
  match params now send the tagged form. Migrate such rows or store them as `:string`.
- A binary-storage-typed multitenancy discriminator is now rejected by a verifier (it
  would scope vertex filters, edge tenant params, traversal, and RLS paths
  inconsistently).
- `AshAge.DataLayer.Info.attribute_types/1` now returns `{type, constraints}` tuples
  (previously bare types) so constraints reach the encode/decode paths;
  `AshAge.Type.Cast.serialize_value/2` and `coerce_value/2` accept both bare types
  and `{type, constraints}` specs.
- `update/2` and `destroy/2` now return `Ash.Error.Changes.StaleRecord` (was
  `Ash.Error.Query.NotFound`) when the primary-key + scoping-filter `WHERE`
  matches no row — the Ash data-layer contract for a record-based mutation whose
  row is gone or excluded by a filter (`NotFound` is for identifier lookups;
  `StaleRecord` is what the reference ETS data layer and Ash core return, and what
  Ash's bulk update/destroy paths pattern-match). `destroy/2` previously returned
  `:ok` unconditionally on a no-match (`DETACH DELETE` gives no matched/unmatched
  signal); it now detects the 0-row case (via `RETURN n`) and surfaces
  `StaleRecord`, so a scoping-denied or already-deleted destroy is observable and
  consistent with `update/2`.

### Security

- **Cross-tenant write/delete closed.** ash_age now advertises
  `can?(:changeset_filter) → true` and honors `changeset.filter` in `update`/
  `destroy`, translating it into the Cypher `WHERE` (AND-ed with the primary-key
  match). Previously the data layer matched mutations by primary key only and
  silently dropped the tenant/policy scoping filter Ash attaches, so a
  fabricated or non-tenant-scoped changeset carrying another tenant's primary
  key could modify or delete that tenant's rows. Untranslatable filters fail
  **closed** (the mutation is rejected, never silently unscoped). This also makes
  `Ash.Policy` filters apply to mutations.
- Defense-in-depth against Cypher/SQL injection at every identifier interpolation
  site. All dynamic values were already parameterized; this hardens the identifiers
  that are interpolated into the query text:
  - `AshAge.Query.to_cypher/1` now validates the vertex `label` and every `sort`
    field as an AGE identifier before interpolation, and requires `offset`/`limit`
    to be non-negative integers (raising `ArgumentError` otherwise).
  - `AshAge.DataLayer` create/update validate every property key (`SET n.key = $key`)
    and the label as AGE identifiers.
  - `AshAge.Cypher.Parameterized.build/*` now reject any Cypher body containing a
    `$$` sequence — a final centralized guard against breaking out of AGE's
    dollar-quoted literal.
  - `AshAge.Cypher.Parameterized` now validates `return_types` column names and
    types as AGE identifiers before interpolating them into the outer `AS (...)`
    record clause (which sits **outside** AGE's `$$` dollar-quote). On the public
    `AshAge.cypher/5` surface these are caller-controlled, so an unvalidated
    column name was a SQL-injection vector (S5 closeout).
  - The `$$`-body rejection no longer echoes the Cypher body in its
    `ArgumentError` message; that raise bypasses the redaction boundary, so a body
    carrying an interpolated value would otherwise leak it into logs (S5 closeout).
- Error messages no longer leak filtered values or database row contents.
  `AshAge.Errors.UnsupportedFilter` now reports only the operator and referenced
  field name (never the filtered value). `CreateFailed`/`QueryFailed`/`UpdateFailed`
  surface only the PostgreSQL SQLSTATE code (and constraint name), never the
  Postgres `DETAIL` line that echoes offending values. A regression test pins the
  never-interpolate guarantee: values reach Cypher only as the `$1` parameter.

## [0.2.6] - 2026-02-14

### Fixed

- Removed all phantom references to non-existent modules and features from documentation
- `usage-rules.md`: Corrected Postgrex extension module name (`AshAge.Type.Agtype.Extension` → `AshAge.Postgrex.AgtypeExtension`)
- `usage-rules.md`: Removed phantom `traverse()`, `neighbors()`, `find_path()` examples (not implemented)
- `usage-rules.md`: Replaced phantom depth limits section with actual supported capabilities list
- `AGENTS.md`: Removed phantom `telemetry` and `traversal` modules from dependency levels and Key Files
- `AGENTS.md`: Removed "Adding a New Traversal Pattern" section referencing non-existent files
- `AGENTS.md`: Removed phantom "Breaking depth limits" from Common Pitfalls
- Cleaned up all merged fix branches (local and remote)

## [0.2.5] - 2026-02-14

### Fixed

- README installation section showed `~> 0.1.0` instead of current version

## [0.2.4] - 2026-02-13

### Fixed

- UUID primary key overwritten by AGE internal integer ID — `maybe_put_id` used `Map.put` which unconditionally replaced the UUID extracted from vertex properties; now uses `Map.put_new` to preserve UUID when present
- Static Cypher queries passed `NULL` as third argument to `ag_catalog.cypher()` — AGE rejects this with `invalid_parameter_value`; now omits the params argument entirely for parameterless queries

## [0.2.3] - 2026-02-13

### Fixed

- `AgtypeExtension.encode/1` missing `<<byte_size(value)::int32()>>` length prefix required by Postgrex wire protocol
- `AgtypeExtension.decode/1` missing `<<len::int32(), value::binary-size(len)>>` extraction — Postgrex sends length-prefixed data on the wire

## [0.2.2] - 2026-02-13

### Fixed

- `AgtypeExtension.encode/1` returned `{:ok, value}` tuple instead of raw binary — Postgrex expects iodata, causing `ArgumentError` on all parameterized queries
- Added missing `rollback/2` callback to `AshAge.DataLayer` — Ash calls this to roll back transactions on failure but it was undefined, causing `UndefinedFunctionError`

## [0.2.1] - 2026-02-13

### Fixed

- Error struct field mismatches in `data_layer.ex` — `:message`/`:detail` fields were silently dropped at runtime because the Splode error structs only define `:reason` (and `:query` for `QueryFailed`)
- `QueryFailed` construction in `run_query/2` and `destroy/2` used non-existent `:resource` field instead of `:query`
- Removed phantom `AshAge.Errors.TraversalDepthExceeded` reference from `usage-rules.md` (module does not exist)
- Updated `AGENTS.md` version history to include v0.2.0 and v0.2.1 changes

## [0.2.0] - 2026-02-13

### Added

- `AshAge.Type.Edge` struct for AGE edge data (`id`, `label`, `start_id`, `end_id`, `properties`)
- Real agtype parser in `AshAge.Type.Agtype` — decodes `::vertex`, `::edge`, `::path` suffixes and scalar values
- Vertex-to-resource attribute mapping in `AshAge.Type.Cast` with type coercion (ISO8601 → Date/DateTime)
- DSL transformer validation: `ValidateGraph`, `EnsureLabelled`, `ValidateLabelFormat`
- Idempotent migration helpers — `create_age_graph/1`, `create_vertex_label/2`, `create_edge_label/2` now check catalog before creating

### Changed

- `AshAge.DataLayer.Info` reads all config dynamically from the resource's Spark DSL instead of hard-coded values
- `AshAge.Cypher.Parameterized` wraps Cypher in `ag_catalog.cypher()` with JSON-encoded `$1` parameter
- `AshAge.Query` generates proper `MATCH/WHERE/RETURN/ORDER BY/SKIP/LIMIT` Cypher and accumulates params in a map
- `AshAge.Query.add_param/2` correctly accumulates parameters with `$paramN` references

### Fixed

- Postgrex extension module reference: `AshAge.Type.Agtype.Extension` → `AshAge.Postgrex.AgtypeExtension` in docs and README
- Removed non-existent `AshAge.Cypher.Traversal` from doc groups in `mix.exs`

## [0.1.2] - 2026-02-13

### Added

- Add `AshAge` root module with complete setup documentation
- Add `mix ash_age.install` task for printing setup instructions
- Add `mix ash_age.gen.migration` task for generating AGE migrations
- Add `mix ash_age.verify` task for runtime AGE configuration verification
- Implement `AshAge.Session` module with `setup/1` for `after_connect` hook
- Implement `AshAge.Migration` module with graph, label, and index helpers
- Add unit tests for Session, Migration, and Mix task modules

## [0.1.1] - 2026-02-13

### Fixed

- Add missing `:filters` and `:sort` fields to `AshAge.Query` struct
- Fix pattern match arity in `AshAge.Query.to_cypher/1`
- Add module aliases to satisfy Credo strict checks
- Replace `cond` with `if/else` in `AshAge.Type.Agtype`
- Fix `mix docs` CI step to use correct MIX_ENV

## [0.1.0] - 2025-01-01

### Added

- Initial release of AshAge DataLayer for Apache AGE
- Cypher query generation from Ash queries
- Vertex and Edge resource support
- Custom Ash types: `Agtype`, `Vertex`, `Edge`, `Path`
- Graph creation and management via `AshAge.Migration`
- Session-based AGE graph binding via `AshAge.Session`
- Parameterized Cypher queries for safe value interpolation
- Query filtering with Ash filter translation

[Unreleased]: https://github.com/baselabs/ash_age/compare/baselabs_ash_age-v3.0.0...HEAD
[3.0.0]: https://github.com/baselabs/ash_age/compare/v2.2.1...baselabs_ash_age-v3.0.0
[2.2.1]: https://github.com/baselabs/ash_age/compare/v2.2.0...v2.2.1
[2.2.0]: https://github.com/baselabs/ash_age/compare/v2.1.0...v2.2.0
[2.1.0]: https://github.com/baselabs/ash_age/compare/v2.0.0...v2.1.0
[2.0.0]: https://github.com/baselabs/ash_age/compare/v1.0.1...v2.0.0
[1.0.1]: https://github.com/baselabs/ash_age/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/baselabs/ash_age/compare/v0.2.6...v1.0.0
[0.2.6]: https://github.com/baselabs/ash_age/compare/v0.2.5...v0.2.6
[0.2.5]: https://github.com/baselabs/ash_age/compare/v0.2.4...v0.2.5
[0.2.4]: https://github.com/baselabs/ash_age/compare/v0.2.3...v0.2.4
[0.2.3]: https://github.com/baselabs/ash_age/compare/v0.2.2...v0.2.3
[0.2.2]: https://github.com/baselabs/ash_age/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/baselabs/ash_age/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/baselabs/ash_age/compare/v0.1.2...v0.2.0
[0.1.2]: https://github.com/baselabs/ash_age/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/baselabs/ash_age/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/baselabs/ash_age/releases/tag/v0.1.0
