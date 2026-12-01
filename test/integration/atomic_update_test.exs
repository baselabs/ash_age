# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.AtomicUpdateTest do
  use AshAge.DataCase, async: false
  @moduletag :integration

  require Ash.Query

  alias Ash.Error.Changes.StaleRecord
  alias Ash.Query.Operator.Basic.{Minus, Plus, Times}
  alias Ash.Query.Ref
  alias Ash.Resource.Info, as: ResourceInfo

  defmodule Counter do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph :itest_atomic_update
      repo AshAge.TestRepo
      label :Counter
    end

    attributes do
      uuid_primary_key :id
      attribute :count, :integer, allow_nil?: false, public?: true
      attribute :name, :string, public?: true
    end

    relationships do
      belongs_to :parent, __MODULE__ do
        public? true
      end
    end

    actions do
      default_accept [:count, :name, :parent_id]
      defaults [:read, update: :*, create: :*]
    end
  end

  # A resource whose attribute name is a Cypher keyword (`:count` is also the
  # resource's integer attr) — proves backtick-quoting on the SET target. The
  # probe D-row showed bare n.count mis-parses (count() aggregate collision).
  defmodule KeywordAttr do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph :itest_atomic_kwattr
      repo AshAge.TestRepo
      label :KeywordAttr
    end

    attributes do
      uuid_primary_key :id
      # `count` collides with Cypher's count() aggregate keyword.
      attribute :count, :integer, allow_nil?: false, public?: true
    end

    actions do
      default_accept [:count]
      defaults [:read, update: :*, create: :*]
    end
  end

  defp ref(resource), do: %Ref{attribute: ResourceInfo.attribute(resource, :count)}
  defp plus(n, resource \\ Counter), do: %Plus{left: ref(resource), right: n}
  defp minus(n), do: %Minus{left: ref(Counter), right: n}
  defp times(n), do: %Times{left: ref(Counter), right: n}

  test "a no-op update is stale when its filter excludes the record" do
    with_graph(:itest_atomic_update, fn ->
      counter = Ash.create!(Counter, %{count: 10, name: "counter"})
      changeset = Ash.Changeset.for_update(counter, :update)

      assert {:ok, %{id: id, count: 10}} = Ash.update(Ash.Changeset.filter(changeset, count: 10))
      assert id == counter.id

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               Ash.update(Ash.Changeset.filter(changeset, count: 20))

      assert Enum.any?(errors, &match?(%StaleRecord{}, &1))
    end)
  end

  for atomic_upgrade? <- [false, true] do
    test "an atomic update preserves a loaded relationship with atomic upgrade #{atomic_upgrade?}" do
      with_graph(:itest_atomic_update, fn ->
        parent = Ash.create!(Counter, %{count: 10})
        child = Ash.create!(Counter, %{count: 1, parent_id: parent.id})
        child = Ash.load!(child, :parent)
        assert child.parent.id == parent.id

        updated =
          child
          |> Ash.Changeset.for_update(:update)
          |> Ash.Changeset.atomic_update(:count, plus(1))
          |> Ash.update!(authorize?: false, atomic_upgrade?: unquote(atomic_upgrade?))

        assert updated.count == 2
        assert updated.parent == child.parent
      end)
    end
  end

  test "a bulk no-op returns the matched slice with nulls ordered first" do
    with_graph(:itest_atomic_update, fn ->
      Ash.create!(Counter, %{count: 1, name: "included"})
      expected = Ash.create!(Counter, %{count: 2})
      Ash.create!(Counter, %{count: 3, name: "included"})
      Ash.create!(Counter, %{count: 4, name: "excluded"})

      query =
        Counter
        |> Ash.Query.filter(count < 4)
        |> Ash.Query.sort(name: :asc_nils_first, count: :desc)
        |> Ash.Query.limit(1)

      assert %Ash.BulkResult{status: :success, records: [matched]} =
               Ash.bulk_update!(query, :update, %{}, strategy: [:atomic], return_records?: true)

      assert matched.id == expected.id
      assert matched.count == expected.count
    end)
  end

  describe "atomic updates (per-record update/2 path)" do
    test "an atomic increment writes the derived value" do
      with_graph(:itest_atomic_update, fn ->
        c = Ash.create!(Counter, %{count: 10, name: "a"})

        updated =
          Ash.Changeset.for_update(c, :update)
          |> Ash.Changeset.atomic_update(:count, plus(1))
          |> Ash.update!()

        assert updated.count == 11
      end)
    end

    test "atomic decrement and multiply" do
      with_graph(:itest_atomic_update, fn ->
        c = Ash.create!(Counter, %{count: 20, name: "a"})

        dec =
          Ash.Changeset.for_update(c, :update)
          |> Ash.Changeset.atomic_update(:count, minus(5))
          |> Ash.update!()

        assert dec.count == 15

        mul =
          Ash.Changeset.for_update(dec, :update)
          |> Ash.Changeset.atomic_update(:count, times(2))
          |> Ash.update!()

        assert mul.count == 30
      end)
    end

    test "atomic + plain attribute set together (multi-property SET)" do
      with_graph(:itest_atomic_update, fn ->
        c = Ash.create!(Counter, %{count: 5, name: "old"})

        updated =
          Ash.Changeset.for_update(c, :update)
          |> Ash.Changeset.change_attribute(:name, "new")
          |> Ash.Changeset.atomic_update(:count, plus(1))
          |> Ash.update!()

        assert updated.count == 6
        assert updated.name == "new"
      end)
    end

    test "an atomic assignment takes precedence over a plain assignment to the same field" do
      with_graph(:itest_atomic_update, fn ->
        c = Ash.create!(Counter, %{count: 10, name: "a"})

        updated =
          Ash.Changeset.for_update(c, :update)
          |> Ash.Changeset.change_attribute(:count, 99)
          |> Ash.Changeset.atomic_update(:count, plus(1))
          |> Ash.update!()

        # old=10; atomics-last-wins → 10+1 = 11 (NOT 99).
        assert updated.count == 11
      end)
    end
  end

  describe "keyword-named attribute" do
    test "atomic increment on an attr named :count (Cypher keyword)" do
      with_graph(:itest_atomic_kwattr, fn ->
        k = Ash.create!(KeywordAttr, %{count: 7})

        updated =
          Ash.Changeset.for_update(k, :update)
          |> Ash.Changeset.atomic_update(:count, plus(1, KeywordAttr))
          |> Ash.update!()

        assert updated.count == 8
      end)
    end
  end

  describe "upsert with atomic expressions" do
    defmodule UpsertCounter do
      use Ash.Resource,
        domain: AshAge.TestDomain,
        validate_domain_inclusion?: false,
        data_layer: AshAge.DataLayer

      age do
        graph :itest_atomic_upsert
        repo AshAge.TestRepo
        label :UpsertCounter
      end

      identities do
        identity :name, [:name]
      end

      attributes do
        uuid_primary_key :id
        attribute :name, :string, allow_nil?: false, public?: true
        attribute :count, :integer, public?: true
      end

      actions do
        default_accept [:name, :count]
        defaults [:read]

        create :upsert do
          upsert? true
          upsert_identity :name
        end
      end
    end

    test "an upsert action carrying atomics fails closed (not a silent drop or a race)" do
      with_graph(:itest_atomic_upsert, fn ->
        assert {:error, _} =
                 Ash.Changeset.for_create(UpsertCounter, :upsert, %{name: "x", count: 1})
                 |> Ash.Changeset.atomic_update(:count, plus(1))
                 |> Ash.create()
      end)
    end
  end

  # A :attribute multitenant resource for the bulk (update_query) path. The atomic
  # bulk dispatch (Ash's do_atomic_update) requires the tenant on the QUERY — the
  # documented Ash contract for bulk ops (set_tenant before the action; the
  # stream/per-record path tolerates opts-tenant, the atomic path does not).
  defmodule TenantCounter do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    multitenancy do
      strategy(:attribute)
      attribute(:org_id)
    end

    age do
      graph :itest_atomic_bulk_tenant
      repo AshAge.TestRepo
      label :TenantCounter
    end

    attributes do
      attribute :org_id, :string, primary_key?: true, allow_nil?: false, public?: true
      uuid_primary_key :id
      attribute :count, :integer, allow_nil?: false, public?: true
      attribute :name, :string, public?: true
    end

    actions do
      default_accept [:count, :name]
      defaults [:read, :create, update: :*]
    end
  end

  describe "bulk update (update_query/4 path)" do
    test "an atomic bulk increment updates each matching record" do
      with_graph(:itest_atomic_update, fn ->
        for _ <- 1..3, do: {:ok, _} = Ash.create(Counter, %{count: 10, name: "go"})
        for _ <- 1..2, do: {:ok, _} = Ash.create(Counter, %{count: 10, name: "stay"})

        query = Counter |> Ash.Query.for_read(:read) |> Ash.Query.filter(name == "go")

        assert %Ash.BulkResult{status: :success, error_count: 0} =
                 Ash.bulk_update(query, :update, %{},
                   strategy: [:atomic],
                   atomic_update: %{count: plus(1)}
                 )

        go = Counter |> Ash.Query.for_read(:read) |> Ash.Query.filter(name == "go") |> Ash.read!()

        stay =
          Counter |> Ash.Query.for_read(:read) |> Ash.Query.filter(name == "stay") |> Ash.read!()

        assert length(go) == 3
        assert Enum.all?(go, &(&1.count == 11))
        assert Enum.all?(stay, &(&1.count == 10))
      end)
    end

    test "bulk update on a Cypher-keyword filter attr (count) — filter + SET backtick together" do
      # Regression for the keyword-attr collision: filtering on `count` (a Cypher
      # keyword) emits `n.`count`` in WHERE; the SET side emits `n.`count`` too.
      # Bare `n.count` in either place is a syntax error in AGE.
      with_graph(:itest_atomic_kwattr, fn ->
        {:ok, _} = Ash.create(KeywordAttr, %{count: 1})
        {:ok, _} = Ash.create(KeywordAttr, %{count: 1})
        {:ok, _} = Ash.create(KeywordAttr, %{count: 9})

        query = KeywordAttr |> Ash.Query.for_read(:read) |> Ash.Query.filter(count == 1)

        assert %Ash.BulkResult{status: :success, error_count: 0} =
                 Ash.bulk_update(query, :update, %{},
                   strategy: [:atomic],
                   atomic_update: %{count: plus(1, KeywordAttr)}
                 )

        ones =
          KeywordAttr |> Ash.Query.for_read(:read) |> Ash.Query.filter(count == 2) |> Ash.read!()

        assert length(ones) == 2
      end)
    end

    test "a bulk update increments only matching rows in the requested tenant" do
      with_graph(:itest_atomic_bulk_tenant, fn ->
        for _ <- 1..3,
            do: {:ok, _} = Ash.create(TenantCounter, %{count: 1, name: "go"}, tenant: "org-a")

        {:ok, _} = Ash.create(TenantCounter, %{count: 1, name: "go"}, tenant: "org-b")
        {:ok, b_other} = Ash.create(TenantCounter, %{count: 1, name: "go"}, tenant: "org-b")

        # Tenant on the QUERY (Ash bulk contract). A buggy unscoped SET would bump
        # B's `name == "go"` row too.
        query =
          TenantCounter
          |> Ash.Query.for_read(:read)
          |> Ash.Query.filter(name == "go")
          |> Ash.Query.set_tenant("org-a")

        assert %Ash.BulkResult{status: :success, error_count: 0} =
                 Ash.bulk_update(query, :update, %{},
                   strategy: [:atomic],
                   tenant: "org-a",
                   atomic_update: %{count: plus(1, TenantCounter)}
                 )

        a_rows = Ash.read!(TenantCounter, tenant: "org-a")
        assert length(a_rows) == 3
        assert Enum.all?(a_rows, &(&1.count == 2))

        # B: every row still count == 1 (the matched-go row AND the other).
        b_rows = Ash.read!(TenantCounter, tenant: "org-b")
        assert length(b_rows) == 2
        assert Enum.all?(b_rows, &(&1.count == 1))
        assert b_other.id in Enum.map(b_rows, & &1.id)
      end)
    end

    test "0-match bulk update returns success (not an error)" do
      with_graph(:itest_atomic_update, fn ->
        {:ok, _} = Ash.create(Counter, %{count: 5, name: "x"})

        query = Counter |> Ash.Query.for_read(:read) |> Ash.Query.filter(name == "missing")

        assert %Ash.BulkResult{status: :success, error_count: 0} =
                 Ash.bulk_update(query, :update, %{},
                   strategy: [:atomic],
                   atomic_update: %{count: plus(1)}
                 )

        # Unchanged.
        assert hd(Ash.read!(Counter)).count == 5
      end)
    end

    test "a duplicate-PK-in-graph anomaly fails closed on the default bulk_update path" do
      # AGE enforces no PK uniqueness; a duplicate-PK vertex (external) under a
      # bulk_update filter would SET every physical row. The fail-closed guard
      # runs even when the caller does not request returned records.
      with_graph(:itest_atomic_update, fn ->
        {:ok, c} = Ash.create(Counter, %{count: 5, name: "dup"})

        # Inject a same-graph duplicate sharing c's id (AGE allows it; Ash never would).
        assert {:ok, _} =
                 cypher_query(
                   :itest_atomic_update,
                   "CREATE (n:Counter) SET n.`id` = $id, n.`count` = $count, n.`name` = $name",
                   %{"id" => c.id, "count" => 5, "name" => "dup"}
                 )

        query = Counter |> Ash.Query.for_read(:read) |> Ash.Query.filter(name == "dup")

        statements =
          capture_sql(fn ->
            result =
              Ash.bulk_update(query, :update, %{},
                strategy: [:atomic],
                atomic_update: %{count: plus(1)},
                return_errors?: true
              )

            assert result.status == :error
            assert result.error_count >= 1
          end)

        assert [check] = Enum.filter(statements, &String.contains?(&1, "ag_catalog.cypher"))
        assert check =~ "count(n) AS cnt"
        assert Enum.map(Ash.read!(Counter), & &1.count) == [5, 5]
      end)
    end

    test "return_records? returns the updated records" do
      with_graph(:itest_atomic_update, fn ->
        {:ok, _} = Ash.create(Counter, %{count: 1, name: "go"})
        {:ok, _} = Ash.create(Counter, %{count: 1, name: "go"})

        query = Counter |> Ash.Query.for_read(:read) |> Ash.Query.filter(name == "go")

        assert %Ash.BulkResult{status: :success, records: records} =
                 Ash.bulk_update(query, :update, %{},
                   strategy: [:atomic],
                   atomic_update: %{count: plus(1)},
                   return_records?: true
                 )

        assert length(records) == 2
        assert Enum.all?(records, &(&1.count == 2))
      end)
    end
  end
end
