# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.ManualRelationships.TraverseTest do
  use ExUnit.Case, async: true

  alias Ash.Error.Invalid.TenantRequired
  alias Ash.Resource.Info, as: ResourceInfo
  alias Ash.Resource.ManualRelationship.Context
  alias AshAge.ManualRelationships.Traverse

  # ---- build_traverse/1 (pure Cypher builder) ----

  defp base_spec(overrides \\ %{}) do
    Map.merge(
      %{
        direction: :outgoing,
        edge_label: :LINK,
        min_depth: 1,
        max_depth: 3,
        src_label: "Node",
        dest_label: "Node",
        src_pkey: [:id],
        dest_pkey: [:id],
        tenant_attr: nil,
        tenant: nil,
        per_hop_scope?: false,
        ids: [%{"id" => "a"}]
      },
      overrides
    )
  end

  test "outgoing builds a directed variable-length pattern, UNWIND source-match, scalar src return" do
    {cypher, params} = Traverse.build_traverse(base_spec())

    assert cypher =~ "UNWIND $ids AS sid"
    assert cypher =~ "MATCH (a:Node)-[:LINK*1..3]->(b:Node)"
    assert cypher =~ "WHERE a.`id` = sid.`id`"
    assert cypher =~ "RETURN a.`id` AS s1, b.`id` AS d1"
    # No SQL DISTINCT — per-path rows are returned so row_count is pre-dedup (§5.4).
    refute cypher =~ "DISTINCT"
    # never-interpolate: the id VALUE lives only in params, referenced as $ids.
    assert cypher =~ "$ids"
    assert params == %{"ids" => [%{"id" => "a"}]}
    refute cypher =~ ~s(= "a")
    # No bound path variable — this AGE build rejects `p =` + ALL(nodes(p)) (probe P-S5b).
    refute cypher =~ "p ="
  end

  test "incoming reverses the arrow" do
    {cypher, _} = Traverse.build_traverse(base_spec(%{direction: :incoming}))
    assert cypher =~ "MATCH (a:Node)<-[:LINK*1..3]-(b:Node)"
    refute cypher =~ "p ="
  end

  test "both is undirected (honors the S4 :both contract)" do
    {cypher, _} = Traverse.build_traverse(base_spec(%{direction: :both}))
    assert cypher =~ "MATCH (a:Node)-[:LINK*1..3]-(b:Node)"
    refute cypher =~ "->"
    refute cypher =~ "<-"
  end

  test "composite PK matches every field via sid.<field> and returns per-field scalars" do
    {cypher, params} =
      Traverse.build_traverse(
        base_spec(%{src_pkey: [:org_id, :node_id], ids: [%{"org_id" => "o", "node_id" => "n"}]})
      )

    assert cypher =~ "WHERE a.`org_id` = sid.`org_id` AND a.`node_id` = sid.`node_id`"
    assert cypher =~ "RETURN a.`org_id` AS s1, a.`node_id` AS s2, b.`id` AS d1"
    assert params == %{"ids" => [%{"org_id" => "o", "node_id" => "n"}]}
  end

  test ":attribute per-hop scope expands to a fixed-length UNION scoping every node (AGE lacks ALL(nodes(p)) — probe P-S5b)" do
    {cypher, params} =
      Traverse.build_traverse(
        base_spec(%{
          min_depth: 1,
          max_depth: 2,
          tenant_attr: "tenant_id",
          tenant: "t-1",
          per_hop_scope?: true
        })
      )

    # P-S5b = NO fallback: no bound path variable, no ALL(nodes(p)); one basic-MATCH
    # branch per length, UNION ALL'd, UNWIND repeated per branch, every node scoped.
    # `ALL(n` (not `ALL(`) so this doesn't false-fail on the `UNION ALL` keyword.
    refute cypher =~ "ALL(n"
    refute cypher =~ "nodes(p)"
    refute cypher =~ "p ="
    assert cypher =~ " UNION ALL "
    # 2 length branches => "UNWIND $ids AS sid" appears twice => 3 split parts.
    assert length(String.split(cypher, "UNWIND $ids AS sid")) == 3
    # L1: direct edge, both endpoints scoped.
    assert cypher =~ "MATCH (a:Node)-[:LINK]->(b:Node)"
    # L2: one unlabeled intermediate, all three nodes scoped.
    assert cypher =~ "MATCH (a:Node)-[:LINK]->(m1)-[:LINK]->(b:Node)"
    assert cypher =~ "a.`tenant_id` = $tenant"
    assert cypher =~ "m1.`tenant_id` = $tenant"
    assert cypher =~ "b.`tenant_id` = $tenant"
    assert cypher =~ "WHERE a.`id` = sid.`id` AND"
    assert cypher =~ "RETURN a.`id` AS s1, b.`id` AS d1"
    assert params == %{"ids" => [%{"id" => "a"}], "tenant" => "t-1"}
  end

  test "min_depth is honored in the pattern" do
    {cypher, _} = Traverse.build_traverse(base_spec(%{min_depth: 2, max_depth: 4}))
    assert cypher =~ "*2..4"
  end

  test "a non-identifier edge label is rejected" do
    assert_raise ArgumentError, fn ->
      Traverse.build_traverse(base_spec(%{edge_label: :"bad-label"}))
    end
  end

  # ---- validate_opts!/1 ----

  test "validate_opts! requires max_depth >= 1 and min <= max" do
    assert_raise ArgumentError, fn -> Traverse.validate_opts!(edge_label: :LINK, max_depth: 0) end

    assert_raise ArgumentError, fn ->
      Traverse.validate_opts!(edge_label: :LINK, max_depth: 2, min_depth: 3)
    end

    assert_raise ArgumentError, fn ->
      Traverse.validate_opts!(edge_label: :LINK, max_depth: :x)
    end

    assert_raise ArgumentError, fn -> Traverse.validate_opts!(max_depth: 2) end

    assert_raise ArgumentError, fn ->
      Traverse.validate_opts!(edge_label: :LINK, max_depth: 2, direction: :sideways)
    end

    assert {:LINK, :outgoing, 1, 2} = Traverse.validate_opts!(edge_label: :LINK, max_depth: 2)
  end

  # ---- scope_decision/4 (per-hop tenant-scope decision) ----

  test "scope_decision scopes when either endpoint is :attribute; none when neither" do
    # neither tenant-scoped by attribute -> no per-hop scope
    assert Traverse.scope_decision(nil, nil, nil, nil) == :none
    assert Traverse.scope_decision(:context, nil, :context, nil) == :none
    # self-referential :attribute (same discriminator) -> scope by it
    assert Traverse.scope_decision(:attribute, "org_id", :attribute, "org_id") == {:ok, "org_id"}
    # dest-only :attribute -> scope by dest
    assert Traverse.scope_decision(nil, nil, :attribute, "org_id") == {:ok, "org_id"}
    # source-only :attribute (dest not :attribute) -> scope by SOURCE (the fix:
    # this combo was previously left unscoped / fail-open)
    assert Traverse.scope_decision(:attribute, "org_id", nil, nil) == {:ok, "org_id"}
    assert Traverse.scope_decision(:attribute, "org_id", :context, nil) == {:ok, "org_id"}
  end

  test "scope_decision fails closed when both endpoints are :attribute with different discriminators" do
    # a single UNION scope can't honor two discriminator dimensions -> fail closed
    assert Traverse.scope_decision(:attribute, "org_id", :attribute, "account_id") ==
             {:error, :mixed_attribute}
  end

  test "collects each source key once per destination after decoding typed keys" do
    rows = [
      [~s("2024-01-01"), ~s("x"), "1"],
      [~s("2024-01-01"), ~s("x"), "1"],
      [~s("2024-01-01"), ~s("x"), "2"],
      [~s("2024-01-02"), ~s("x"), "1"]
    ]

    assert Traverse.candidate_keys(rows, [:day], %{day: :date}, [:id, :version], %{}) == %{
             %{id: "x", version: 1} =>
               MapSet.new([%{day: ~D[2024-01-01]}, %{day: ~D[2024-01-02]}]),
             %{id: "x", version: 2} => MapSet.new([%{day: ~D[2024-01-01]}])
           }
  end

  # ---- RLS routing (fail-closed, DB-free) ----

  # An :attribute source declaring rls_guc. rls_guc requires :attribute (S6
  # verifier), so a blank context.tenant fails closed BEFORE any query — no DB.
  defmodule RlsSource do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:traverse_rls)
      repo(AshAge.TestRepo)
      rls_guc("ash_age.tenant_id")
    end

    multitenancy do
      strategy(:attribute)
      attribute(:tenant_id)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:tenant_id, :uuid, public?: true)
    end

    relationships do
      has_many :descendants, __MODULE__ do
        public?(true)

        manual(
          {AshAge.ManualRelationships.Traverse,
           edge_label: :LINK, direction: :outgoing, max_depth: 2, min_depth: 1}
        )
      end
    end
  end

  test "a traversal on an RLS resource requires a tenant before querying" do
    rel = ResourceInfo.relationship(RlsSource, :descendants)
    records = [%{id: Ash.UUID.generate()}]
    context = %Context{relationship: rel, tenant: nil}
    opts = [edge_label: :LINK, direction: :outgoing, max_depth: 2, min_depth: 1]

    assert {:error, %TenantRequired{resource: RlsSource}} = Traverse.load(records, opts, context)
  end
end
