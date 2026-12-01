# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.AggregateTest do
  use AshAge.DataCase, async: false
  @moduletag :integration

  require Ash.Query

  alias Ash.Error.Invalid
  alias Ash.Error.Query.InvalidQuery
  alias AshAge.Errors.UnsupportedFilter

  # Plain (non-multitenant) resource for count/sum/avg/min/max/exists, sub-filters,
  # main-filter interaction, and the 0-row case.
  defmodule Item do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph :itest_aggregate
      repo AshAge.TestRepo
      label :Item
    end

    attributes do
      uuid_primary_key :id, source: :item_key
      attribute :name, :string, public?: true
      attribute :amount, :integer, allow_nil?: false, public?: true
      attribute :other_amount, :integer, public?: true
      attribute :price, :decimal, public?: true
    end

    aggregates do
      count :large_items, __MODULE__ do
        filter expr(amount > 15)
      end
    end

    actions do
      defaults [:read]

      create :create do
        primary? true
        accept [:name, :amount, :other_amount, :price]
      end
    end
  end

  # :attribute multitenant resource for the cross-tenant isolation tripwire (F4):
  # aggregate under tenant A must count ONLY A's rows even when B has rows too.
  defmodule TenantItem do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    multitenancy do
      strategy(:attribute)
      attribute(:org_id)
    end

    age do
      graph :itest_aggregate_tenant
      repo AshAge.TestRepo
      label :TenantItem
    end

    attributes do
      attribute :org_id, :string, primary_key?: true, allow_nil?: false, public?: true
      uuid_primary_key :id
      attribute :amount, :integer, allow_nil?: false, public?: true
    end

    actions do
      default_accept [:org_id, :amount]
      defaults [:read]

      create :create do
        primary? true
        accept [:org_id, :amount]
      end
    end
  end

  describe "count/sum/avg/min/max over the resource's own records" do
    test "count returns the number of matched vertices" do
      with_graph(:itest_aggregate, fn ->
        for amount <- [10, 20, 30], do: {:ok, _} = create(Item, %{amount: amount})

        assert {:ok, %{count: 3}} = Ash.aggregate(Item, {:count, :count})
      end)
    end

    test "sum/avg/min/max return the correct aggregate value" do
      with_graph(:itest_aggregate, fn ->
        for amount <- [10, 20, 30], do: {:ok, _} = create(Item, %{amount: amount})

        assert {:ok, %{total: 60}} = Ash.aggregate(Item, {:total, :sum, [field: :amount]})
        assert {:ok, %{mean: 20.0}} = Ash.aggregate(Item, {:mean, :avg, [field: :amount]})
        assert {:ok, %{lo: 10}} = Ash.aggregate(Item, {:lo, :min, [field: :amount]})
        assert {:ok, %{hi: 30}} = Ash.aggregate(Item, {:hi, :max, [field: :amount]})
      end)
    end

    test "exists returns a boolean (true when rows present, false when none)" do
      with_graph(:itest_aggregate, fn ->
        assert {:ok, %{any: false}} = Ash.aggregate(Item, {:any, :exists})

        {:ok, _} = create(Item, %{amount: 1})

        statements =
          capture_sql(fn ->
            assert {:ok, %{any: true}} = Ash.aggregate(Item, {:any, :exists})
          end)

        assert [statement] = Enum.filter(statements, &String.contains?(&1, "MATCH (n:Item)"))
        assert statement =~ ~r/RETURN true AS agg0(?: SKIP 0)? LIMIT 1/
      end)
    end

    test "0-row count returns 0 (not an error)" do
      with_graph(:itest_aggregate, fn ->
        assert {:ok, %{count: 0}} = Ash.aggregate(Item, {:count, :count})
      end)
    end
  end

  describe "aggregate respects the main query filter" do
    test "aggregates use the sorted and sliced matching rows" do
      with_graph(:itest_aggregate, fn ->
        for amount <- [10, 20, 30, 40], do: {:ok, _} = create(Item, %{amount: amount})

        query =
          Item
          |> Ash.Query.for_read(:read)
          |> Ash.Query.filter(amount > 15)
          |> Ash.Query.sort(amount: :desc)
          |> Ash.Query.offset(1)
          |> Ash.Query.limit(1)

        assert Ash.count!(query) == 1
        assert {:ok, %{selected: 30}} = Ash.aggregate(query, {:selected, :min, field: :amount})

        assert {:ok, %{selected: 20}} =
                 Ash.aggregate(
                   query,
                   {:selected, :min, field: :amount, query: [filter: [amount: [less_than: 40]]]}
                 )

        empty_slice = Ash.Query.offset(query, 3)
        assert Ash.count!(empty_slice) == 0
        assert {:ok, %{any: false}} = Ash.aggregate(empty_slice, {:any, :exists})
      end)
    end

    test "aggregate with its own sub-filter narrows the set" do
      with_graph(:itest_aggregate, fn ->
        for {name, amount} <- [{"a", 10}, {"b", 20}, {"c", 30}] do
          {:ok, _} = create(Item, %{name: name, amount: amount})
        end

        assert {:ok, %{hi_count: 2}} =
                 Ash.aggregate(
                   Item,
                   {:hi_count, :count, query: [filter: [amount: [greater_than: 15]]]}
                 )
      end)
    end
  end

  test "read loads named and query aggregates independently of the returned rows" do
    with_graph(:itest_aggregate, fn ->
      for amount <- [10, 20, 30], do: {:ok, _} = create(Item, %{amount: amount})

      query =
        Item
        |> Ash.Query.filter(amount < 20)
        |> Ash.Query.limit(1)
        |> Ash.Query.load(:large_items)
        |> Ash.Query.aggregate(:max_amount, :max, Item, field: :amount)

      assert [%{amount: 10, large_items: 2, aggregates: %{max_amount: 30}}] = Ash.read!(query)
    end)
  end

  test "aggregate results use their declared type and default" do
    with_graph(:itest_aggregate, fn ->
      assert {:ok, %{low: 99.0, empty: nil}} =
               Ash.aggregate(Item, [
                 {:low, :min, field: :amount, type: :float, default: 99},
                 {:empty, :min, field: :amount}
               ])

      {:ok, _} = create(Item, %{amount: 12})

      assert {:ok, %{low: 12.0}} =
               Ash.aggregate(Item, {:low, :min, field: :amount, type: :float, default: 99})
    end)
  end

  test "decimal aggregates compare and sum numeric values" do
    with_graph(:itest_aggregate, fn ->
      {:ok, _} = create(Item, %{amount: 1, price: "2.50"})
      {:ok, _} = create(Item, %{amount: 2, price: "10.25"})

      assert {:ok, %{low: low, high: high, total: total}} =
               Ash.aggregate(Item, [
                 {:low, :min, field: :price},
                 {:high, :max, field: :price},
                 {:total, :sum, field: :price}
               ])

      assert Decimal.equal?(low, Decimal.new("2.50"))
      assert Decimal.equal?(high, Decimal.new("10.25"))
      assert Decimal.equal?(total, Decimal.new("12.75"))
    end)
  end

  test "fieldless distinct count uses the stored primary key" do
    with_graph(:itest_aggregate, fn ->
      item = Ash.create!(Item, %{amount: 10})

      Item
      |> Ash.Changeset.for_create(:create, %{amount: 20})
      |> Ash.Changeset.force_change_attribute(:id, item.id)
      |> Ash.create!()

      assert {:ok, %{total: 2, unique: 1}} =
               Ash.aggregate(Item, [{:total, :count}, {:unique, :count, uniq?: true}])
    end)
  end

  test "an unsupported aggregate sub-filter returns an Ash error" do
    query = Ash.Query.filter(Item, amount > other_amount)

    with_graph(:itest_aggregate, fn ->
      assert {:error, %Invalid{errors: errors}} =
               Ash.aggregate(Item, {:count, :count, query: query})

      assert Enum.any?(errors, &match?(%UnsupportedFilter{}, &1))
    end)
  end

  test "aggregates with the same filter share a query" do
    with_graph(:itest_aggregate, fn ->
      for amount <- [10, 20, 30], do: {:ok, _} = create(Item, %{amount: amount})
      large = Ash.Query.filter(Item, amount > 15)
      small = Ash.Query.filter(Item, amount < 20)

      statements =
        capture_sql(fn ->
          assert {:ok, %{large: 2, low: 20, high: 30, small: 1}} =
                   Ash.aggregate(Item, [
                     {:large, :count, query: large},
                     {:low, :min, field: :amount, query: large},
                     {:high, :max, field: :amount, query: large},
                     {:small, :count, query: small}
                   ])
        end)

      queries = Enum.filter(statements, &String.contains?(&1, "MATCH (n:Item)"))
      assert length(queries) == 2
      assert [shared] = Enum.filter(queries, &String.contains?(&1, "min(n.`amount`)"))
      assert shared =~ "count(n)"
      assert shared =~ "max(n.`amount`)"
    end)
  end

  describe "cross-tenant isolation (F4 tripwire)" do
    test ":attribute aggregate under tenant A counts ONLY A's rows" do
      with_graph(:itest_aggregate_tenant, fn ->
        org_a = "org-a"
        org_b = "org-b"

        # Seed 3 rows in A, 2 rows in B (both non-zero, distinct counts — F4 anti-vacuity).
        for _ <- 1..3, do: {:ok, _} = create(TenantItem, %{org_id: org_a, amount: 1}, org_a)
        for _ <- 1..2, do: {:ok, _} = create(TenantItem, %{org_id: org_b, amount: 1}, org_b)

        assert {:ok, %{count: 3}} = Ash.aggregate(TenantItem, {:count, :count}, tenant: org_a)
        # The binding assertion: a buggy unscoped count would return 5, not 3.
        refute match?(
                 {:ok, %{count: 5}},
                 Ash.aggregate(TenantItem, {:count, :count}, tenant: org_a)
               )

        query =
          TenantItem
          |> Ash.Query.aggregate(:tenant_count, :count, TenantItem)
          |> Ash.Query.limit(1)

        assert [%{aggregates: %{tenant_count: 3}}] = Ash.read!(query, tenant: org_a)
        assert [%{aggregates: %{tenant_count: 2}}] = Ash.read!(query, tenant: org_b)
      end)
    end

    test "fieldless distinct count rejects a composite primary key" do
      with_graph(:itest_aggregate_tenant, fn ->
        assert {:error, %Invalid{errors: errors}} =
                 Ash.aggregate(TenantItem, {:count, :count, uniq?: true}, tenant: "org-a")

        assert Enum.any?(errors, &match?(%InvalidQuery{}, &1))
      end)
    end
  end

  # Binary-storage resource for the S7 aggregate guard (M1): min/max/sum/avg over
  # a binary attribute must be rejected — the stored `$age64$` base64 form is not
  # byte-order-preserving, so a comparison aggregate would silently return the
  # lexicographically-extreme base64 string (wrong value + type mismatch).
  defmodule Blob do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph :itest_aggregate_blob
      repo AshAge.TestRepo
      label :Blob
    end

    attributes do
      uuid_primary_key :id
      attribute :data, :binary, allow_nil?: false, public?: true
    end

    actions do
      default_accept [:data]
      defaults [:read]

      create :create do
        primary? true
        accept [:data]
      end
    end
  end

  describe "S7 binary-storage guard (M1 tripwire)" do
    test "min/max/sum/avg over a binary field are rejected, not silently wrong" do
      with_graph(:itest_aggregate_blob, fn ->
        {:ok, _} = create(Blob, %{data: <<1, 2, 3>>})
        {:ok, _} = create(Blob, %{data: <<4, 5, 6>>})

        for kind <- [:min, :max, :sum, :avg] do
          assert {:error, _} = Ash.aggregate(Blob, {kind, kind, [field: :data]}),
                 "binary-field #{kind} aggregate should be rejected"
        end

        # count over binary-storage vertices is fine (counts vertices, not the field).
        assert {:ok, %{count: 2}} = Ash.aggregate(Blob, {:count, :count})
      end)
    end
  end

  defp create(resource, attrs, tenant \\ nil) do
    changeset = resource |> Ash.Changeset.for_create(:create, attrs)

    if tenant do
      Ash.create(changeset, tenant: tenant)
    else
      Ash.create(changeset)
    end
  end
end
