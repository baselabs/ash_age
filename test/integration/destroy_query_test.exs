# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.DestroyQueryTest do
  use AshAge.DataCase, async: false
  @moduletag :integration

  require Ash.Query

  defmodule Thing do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph :itest_destroy_query
      repo AshAge.TestRepo
      label :Thing
    end

    attributes do
      uuid_primary_key :id
      attribute :status, :string, allow_nil?: false, public?: true
      attribute :value, :integer, public?: true
    end

    actions do
      default_accept [:status, :value]
      defaults [:read, :destroy]

      create :create do
        accept [:status, :value]
      end
    end
  end

  defmodule TenantThing do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    multitenancy do
      strategy(:attribute)
      attribute(:org_id)
    end

    age do
      graph :itest_destroy_query_tenant
      repo AshAge.TestRepo
      label :TenantThing
    end

    attributes do
      attribute :org_id, :string, primary_key?: true, allow_nil?: false, public?: true
      uuid_primary_key :id
      attribute :status, :string, allow_nil?: false, public?: true
    end

    actions do
      default_accept [:status]
      defaults [:read, :destroy]

      create :create do
        accept [:status]
      end
    end
  end

  describe "bulk destroy by query" do
    test "deletes only the matched rows; unmatched survive" do
      with_graph(:itest_destroy_query, fn ->
        {:ok, _} = create(Thing, %{status: "active", value: 1})
        {:ok, _} = create(Thing, %{status: "active", value: 2})
        {:ok, _} = create(Thing, %{status: "archived", value: 3})

        query = Thing |> Ash.Query.for_read(:read) |> Ash.Query.filter(status == "active")
        assert %Ash.BulkResult{status: :success} = Ash.bulk_destroy!(query, :destroy, %{})

        remaining = Ash.read!(Thing)
        assert length(remaining) == 1
        assert hd(remaining).status == "archived"
      end)
    end

    test "0-match returns success (not an error)" do
      with_graph(:itest_destroy_query, fn ->
        {:ok, _} = create(Thing, %{status: "active", value: 1})

        query = Thing |> Ash.Query.for_read(:read) |> Ash.Query.filter(status == "missing")
        assert %Ash.BulkResult{status: :success} = Ash.bulk_destroy!(query, :destroy, %{})

        # Nothing deleted.
        assert length(Ash.read!(Thing)) == 1
      end)
    end

    test "honors a query limit — deletes exactly LIMIT rows, not the full set" do
      # Ash does NOT slice the query above the data layer for destroy_query
      # (bulk.ex:622-723), so a user-supplied limit must bound the deletion HERE or
      # it over-deletes. Seed 5, limit(2) → exactly 2 deleted, 3 survive.
      with_graph(:itest_destroy_query, fn ->
        for _ <- 1..5, do: {:ok, _} = create(Thing, %{status: "active", value: 1})

        query =
          Thing
          |> Ash.Query.for_read(:read)
          |> Ash.Query.filter(status == "active")
          |> Ash.Query.limit(2)

        assert %Ash.BulkResult{status: :success} = Ash.bulk_destroy!(query, :destroy, %{})

        assert length(Ash.read!(Thing)) == 3
      end)
    end

    test "returns only the vertex deleted after sorting nulls and applying the slice" do
      with_graph(:itest_destroy_query, fn ->
        {:ok, low} = create(Thing, %{status: "active", value: 1})
        {:ok, middle} = create(Thing, %{status: "active", value: 2})
        {:ok, high} = create(Thing, %{status: "active", value: 3})
        {:ok, missing} = create(Thing, %{status: "active"})
        {:ok, archived} = create(Thing, %{status: "archived", value: 4})

        query =
          Thing
          |> Ash.Query.for_read(:read)
          |> Ash.Query.filter(status == "active")
          |> Ash.Query.sort(value: :desc_nils_last)
          |> Ash.Query.offset(1)
          |> Ash.Query.limit(1)

        {:ok, data_layer_query} = Ash.Query.data_layer_query(query)
        changeset = Ash.Changeset.for_destroy(middle, :destroy)

        statements =
          capture_sql(fn ->
            # Ash streams the public bulk action when the layer cannot embed
            # errors in a query. Exercise the data-layer callback here.
            assert {:ok, [deleted]} =
                     Ash.DataLayer.destroy_query(data_layer_query, changeset, %{
                       return_records?: true
                     })

            assert deleted.id == middle.id
          end)

        assert [statement] = Enum.filter(statements, &String.contains?(&1, "MATCH (n:Thing)"))
        assert statement =~ "DETACH DELETE n RETURN n"

        remaining = Thing |> Ash.read!() |> Enum.map(& &1.id) |> MapSet.new()
        assert remaining == MapSet.new([low.id, high.id, missing.id, archived.id])
      end)
    end
  end

  describe "cross-tenant isolation" do
    test "destroy_query under tenant A deletes only A's rows; B's rows survive" do
      with_graph(:itest_destroy_query_tenant, fn ->
        org_a = "org-a"
        org_b = "org-b"

        # Both tenants have an "active" row with the SAME status.
        {:ok, _} = create(TenantThing, %{status: "active"}, org_a)
        {:ok, a2} = create(TenantThing, %{status: "archived"}, org_a)
        {:ok, b_active} = create(TenantThing, %{status: "active"}, org_b)
        {:ok, b_archived} = create(TenantThing, %{status: "archived"}, org_b)

        # Tenant A destroys all its "active" rows. A buggy unscoped WHERE would
        # delete B's "active" row too (same status, no tenant predicate).
        #
        # The tenant rides the QUERY (Ash.Query.set_tenant/2) — Ash's documented
        # contract for bulk ops: the atomic destroy dispatch (do_atomic_destroy →
        # handle_multitenancy) reads `query.tenant`, which the stream/per-record
        # path also tolerates via opts-tenant but the atomic path does not. With
        # :update_query+:expr_error advertised (this slice), bulk_destroy routes
        # through destroy_query/4, so the tenant MUST be on the query. This is
        # also the first time this tripwire actually exercises destroy_query/4 —
        # pre-slice it silently used the per-record stream fallback.
        query =
          TenantThing
          |> Ash.Query.for_read(:read)
          |> Ash.Query.filter(status == "active")
          |> Ash.Query.set_tenant(org_a)

        assert %Ash.BulkResult{status: :success} =
                 Ash.bulk_destroy!(query, :destroy, %{}, tenant: org_a)

        # A: only "archived" survives (compare data fields, not the whole struct —
        # a freshly-loaded record carries :loaded meta vs the seed's :built).
        assert {:ok, [a_after]} =
                 TenantThing |> Ash.Query.for_read(:read) |> Ash.read(tenant: org_a)

        assert a_after.id == a2.id
        assert a_after.status == "archived"

        # Both rows in tenant B survive.
        assert {:ok, b_remaining} =
                 TenantThing |> Ash.Query.for_read(:read) |> Ash.read(tenant: org_b)

        assert length(b_remaining) == 2
        assert b_active.id in Enum.map(b_remaining, & &1.id)
        assert b_archived.id in Enum.map(b_remaining, & &1.id)
      end)
    end
  end

  defp create(resource, attrs, tenant \\ nil) do
    changeset = resource |> Ash.Changeset.for_create(:create, attrs)
    if tenant, do: Ash.create(changeset, tenant: tenant), else: Ash.create(changeset)
  end
end
