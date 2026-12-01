# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Changes.EdgeCypherTest do
  @moduledoc """
  Unit coverage for `AshAge.Changes.EdgeCypher` — the shared, security-critical
  edge-Cypher builders. Pins the identifier discipline: every property ref is
  backtick-quoted (a Cypher-keyword attribute name — `count`, `label` — must
  not emit a bare ref, which AGE mis-parses as a syntax error), and every VALUE
  rides a `$param`.
  """
  use ExUnit.Case, async: true

  alias AshAge.Changes.EdgeCypher

  describe "source_where/1" do
    test "backtick-quotes the source PK ref, value as param" do
      {clause, params} = EdgeCypher.source_where([{"count", 7}])

      assert clause == "a.`count` = $src_count"
      assert params == %{"src_count" => 7}
    end

    test "composite source PKs AND-join quoted refs" do
      {clause, _params} = EdgeCypher.source_where([{"label", "x"}, {"sum", 3}])

      assert clause == "a.`label` = $src_label AND a.`sum` = $src_sum"
    end
  end

  describe "tenant_where/1" do
    test "backtick-quotes both endpoint refs; each endpoint binds its own param" do
      {clause, params} = EdgeCypher.tenant_where({"label", "count", "s_one", "d_one"})

      assert clause == " AND a.`label` = $tenant AND b.`count` = $dst_tenant"
      assert params == %{"tenant" => "s_one", "dst_tenant" => "d_one"}
    end

    test "non-multitenant destination takes no destination clause" do
      {clause, params} = EdgeCypher.tenant_where({"label", nil, "t1", nil})

      assert clause == " AND a.`label` = $tenant"
      assert params == %{"tenant" => "t1"}
    end
  end

  describe "scoped_write/4" do
    defmodule ParseTenant do
      def parse("org-" <> org), do: org
    end

    defmodule TenantSrc do
      use Ash.Resource,
        domain: AshAge.TestDomain,
        validate_domain_inclusion?: false,
        data_layer: AshAge.DataLayer

      age do
        graph(:edge_cypher_tenant_src)
        repo(AshAge.TestRepo)
        label(:Src)
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:org, :string, public?: true)
      end

      multitenancy do
        strategy(:attribute)
        attribute(:org)
        parse_attribute({ParseTenant, :parse, []})
      end

      actions do
        defaults([:create])
      end
    end

    @tenant_edge %AshAge.Edge{
      name: :rel,
      label: :REL,
      direction: :outgoing,
      destination: TenantSrc,
      properties: []
    }

    test "each endpoint uses its own tenant parser" do
      defmodule TenantDest do
        use Ash.Resource,
          domain: AshAge.TestDomain,
          validate_domain_inclusion?: false,
          data_layer: AshAge.DataLayer

        age do
          graph(:edge_cypher_tenant_src)
          repo(AshAge.TestRepo)
          label(:Dest)
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:org, :string, public?: true)
        end

        multitenancy do
          strategy(:attribute)
          attribute(:org)
        end

        actions do
          defaults([:create])
        end
      end

      edge = %AshAge.Edge{
        name: :rel,
        label: :REL,
        direction: :outgoing,
        destination: TenantDest,
        properties: []
      }

      changeset =
        TenantSrc
        |> Ash.Changeset.for_create(:create, %{})
        |> Ash.Changeset.set_tenant("org-acme")

      assert {:ok, {clause, params}} =
               EdgeCypher.scoped_write(TenantSrc, edge, changeset, fn _graph, scope, _execution ->
                 {:ok, EdgeCypher.tenant_where(scope)}
               end)

      assert clause == " AND a.`org` = $tenant AND b.`org` = $dst_tenant"
      assert params == %{"tenant" => "acme", "dst_tenant" => "org-acme"}
    end

    test "requires a tenant before invoking a scoped endpoint's parser" do
      changeset = Ash.Changeset.for_create(TenantSrc, :create, %{})

      assert {:error, %Ash.Error.Invalid.TenantRequired{resource: TenantSrc}} =
               EdgeCypher.scoped_write(TenantSrc, @tenant_edge, changeset, fn _, _, _ ->
                 flunk("a scoped write requires a tenant")
               end)
    end
  end
end
