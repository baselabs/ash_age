# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.KeywordAttrTest do
  @moduledoc false
  use AshAge.DataCase, async: false
  require Ash.Query
  alias AshAge.DataLayer

  @moduletag :integration

  defmodule AlternateRepo do
    @moduledoc false
    use Ecto.Repo, otp_app: :ash_age, adapter: Ecto.Adapters.Postgres

    def on_transaction_begin(reason), do: send(self(), {:transaction_started, reason})
  end

  defmodule State do
    use Ash.Type.Enum, values: [:open, :closed]
  end

  defmodule Item do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:itest_kw)
      repo(AshAge.TestRepo)
      label(:Item)

      edge :rel do
        label(:REL)
        destination(Item)
        properties([:label, :state])
      end
    end

    attributes do
      attribute(:key, :integer,
        source: :count,
        primary_key?: true,
        allow_nil?: false,
        public?: true,
        writable?: true
      )

      attribute(:title, :string, source: :label, public?: true)
      attribute(:score, :integer, source: :sum, public?: true)
      attribute(:state, State, default: :open, public?: true)
    end

    relationships do
      has_many(:rel, __MODULE__, source_attribute: :key, destination_attribute: :key)

      has_many :kin, __MODULE__ do
        manual(
          {AshAge.ManualRelationships.Traverse,
           [edge_label: :REL, direction: :outgoing, max_depth: 1]}
        )
      end
    end

    actions do
      defaults([:read])

      create :create do
        primary?(true)
        accept([:key, :title, :score])
      end

      update :update do
        primary?(true)
        require_atomic?(false)
        accept([:title, :score])
      end

      destroy :destroy do
        primary?(true)
      end

      update :link do
        require_atomic?(false)
        argument(:to_count, :integer)
        # Edge property named `label` — a Cypher keyword — set on `e`.
        argument(:label, :string)
        argument(:state, State, default: :open)
        change({AshAge.Changes.CreateEdge, edge: :rel, to: :to_count})
      end

      update :unlink do
        require_atomic?(false)
        argument(:to_count, :integer)
        change({AshAge.Changes.DestroyEdge, edge: :rel, to: :to_count})
      end
    end
  end

  defp seed do
    Enum.each(
      [
        %{key: 1, title: "one", score: 10},
        %{key: 2, title: "two", score: 20},
        %{key: 3, title: "three", score: 30}
      ],
      fn attrs ->
        assert {:ok, _} = Item |> Ash.Changeset.for_create(:create, attrs) |> Ash.create()
      end
    )
  end

  test "update matches and SETs through a keyword-named primary key" do
    with_graph("itest_kw", fn ->
      seed()

      item = Item |> Ash.Query.filter(key == 1) |> Ash.read_one!()

      {:ok, updated} =
        item |> Ash.Changeset.for_update(:update, %{title: "uno"}) |> Ash.update()

      assert updated.title == "uno"
      assert updated.key == 1

      assert [%{key: 1}, %{key: 2}, %{key: 3}] =
               Item |> Ash.Query.sort(key: :asc) |> Ash.read!()
    end)
  end

  test "reads stored enum values through enum filters and aggregates" do
    with_graph("itest_kw", fn ->
      seed()

      assert [%{state: :open} | _] = Item |> Ash.Query.filter(state in [:open]) |> Ash.read!()
      assert {:ok, %{phase: :open}} = Ash.aggregate(Item, {:phase, :min, [field: :state]})
    end)
  end

  test "destroy matches through a keyword-named primary key" do
    with_graph("itest_kw", fn ->
      seed()

      item = Item |> Ash.Query.filter(key == 3) |> Ash.read_one!()
      assert :ok = Ash.destroy(item)

      assert {:ok, nil} = Item |> Ash.Query.filter(key == 3) |> Ash.read_one()
    end)
  end

  test "bulk create SETs keyword-named attributes (UNWIND row refs)" do
    with_graph("itest_kw", fn ->
      rows = [%{key: 10, title: "ten", score: 100}, %{key: 11, title: "eleven", score: 110}]

      assert %Ash.BulkResult{status: :success, records: records} =
               Ash.bulk_create(rows, Item, :create, return_records?: true, transaction: :batch)

      assert Enum.map(records, & &1.key) == [10, 11]
    end)
  end

  test "aggregates over keyword-named fields (count(n.`count`), sum(n.`sum`))" do
    with_graph("itest_kw", fn ->
      seed()

      assert {:ok, %{c: 3}} = Ash.aggregate(Item, {:c, :count, [field: :key]})
      assert {:ok, %{t: 60}} = Ash.aggregate(Item, {:t, :sum, [field: :score]})
    end)
  end

  test "edge CRUD with a keyword destination PK and keyword edge property" do
    with_graph("itest_kw", fn ->
      seed()

      one = Item |> Ash.Query.filter(key == 1) |> Ash.read_one!()
      two = Item |> Ash.Query.filter(key == 2) |> Ash.read_one!()

      # CREATE edge: b.`count` = $dst + SET e.`label` = $prop_label
      assert {:ok, _} =
               one
               |> Ash.Changeset.for_update(:link, %{to_count: two.key, label: "kin"})
               |> Ash.update()

      assert kin_counts(1) == [2]

      # DELETE edge: b.`count` = $dst
      assert {:ok, _} =
               one
               |> Ash.Changeset.for_update(:unlink, %{to_count: two.key})
               |> Ash.update()

      assert kin_counts(1) == []
    end)
  end

  test "traversal matches keyword-named source PKs (a.`count` = sid.`count`)" do
    with_graph("itest_kw", fn ->
      seed()

      one = Item |> Ash.Query.filter(key == 1) |> Ash.read_one!()
      two = Item |> Ash.Query.filter(key == 2) |> Ash.read_one!()

      assert {:ok, _} =
               one
               |> Ash.Changeset.for_update(:link, %{to_count: two.key, label: "kin"})
               |> Ash.update()

      assert kin_counts(1) == [2]
    end)
  end

  test "upsert matches through a keyword-named PK (the UPDATE branch of do_upsert)" do
    with_graph("itest_kw", fn ->
      seed()

      assert {:ok, updated} =
               Item
               |> Ash.Changeset.for_create(:create, %{key: 1, title: "uno", score: 11})
               |> Ash.create(upsert?: true)

      assert updated.title == "uno"
      assert updated.score == 11
      # One row for that PK, not two.
      assert [%{score: 11}] = Item |> Ash.Query.filter(key == 1) |> Ash.read!()
    end)
  end

  test "a selected repo owns the transaction, scoped reads, edge hooks, and rollback" do
    config = Keyword.drop(TestRepo.config(), [:name, :pool, :pool_count])
    start_supervised!({AlternateRepo, config})

    with_graph("itest_kw", fn ->
      context = %{data_layer: %{repo: AlternateRepo, timeout: 5_000}}
      reason = %{type: :custom, metadata: %{}, data_layer_context: context.data_layer}

      assert {:error, :finished} =
               DataLayer.transaction(Item, fn -> check_selected_repo(context) end, 6_000, reason)

      assert_receive {:transaction_started, ^reason}
      refute DataLayer.in_transaction?(Item)
      assert Ash.read!(Item) == []
    end)
  end

  defp check_selected_repo(context) do
    assert AlternateRepo.in_transaction?()
    assert DataLayer.in_transaction?(Item)
    refute TestRepo.in_transaction?()

    one = create_with_context(1, context)
    two = create_with_context(2, context)
    query = Item |> Ash.Query.set_context(context) |> Ash.Query.filter(key == 1)

    assert %{key: 1} = Ash.read_one!(query)

    one
    |> Ash.Changeset.for_update(:link, %{to_count: two.key, label: "kin"})
    |> Ash.Changeset.set_context(context)
    |> Ash.update!()

    assert {:ok, [%{count: 1}]} =
             AshAge.cypher(
               AlternateRepo,
               :itest_kw,
               "MATCH (:Item)-[r:REL]->(:Item) RETURN count(r)",
               %{},
               count: :agtype
             )

    DataLayer.rollback(Item, :finished)
  end

  defp create_with_context(key, context) do
    Item
    |> Ash.Changeset.for_create(:create, %{key: key})
    |> Ash.Changeset.set_context(context)
    |> Ash.create!()
  end

  defp kin_counts(pk) do
    Item
    |> Ash.Query.filter(key == ^pk)
    |> Ash.read_one!()
    |> Ash.load!(:kin)
    |> Map.get(:kin)
    |> Enum.map(& &1.key)
  end
end
