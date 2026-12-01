# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.BulkCreateTest do
  use AshAge.DataCase, async: false
  @moduletag :integration

  alias AshAge.Type.Agtype
  alias Ecto.Adapters.SQL

  # ------------------------------------------------------------------
  # Resources
  # ------------------------------------------------------------------

  # Order + sparse-key resource: an :integer idx and an OPTIONAL :string note.
  defmodule Item do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:itest_bulk_item)
      repo(AshAge.TestRepo)
      label(:Item)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:idx, :integer, public?: true)
      attribute(:note, :string, public?: true)
      attribute(:meta, :map, public?: true)
    end

    actions do
      default_accept([:idx, :note, :meta])
      defaults([:read, :create])
    end
  end

  # Binary round-trip resource.
  defmodule Blob do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:itest_bulk_blob)
      repo(AshAge.TestRepo)
      label(:Blob)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:tag, :integer, public?: true)
      attribute(:payload, :binary, public?: true)
    end

    actions do
      default_accept([:tag, :payload])
      defaults([:read, :create])
    end
  end

  # :context multitenant resource.
  defmodule Doc do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:itest_bulk_ctx_base)
      repo(AshAge.TestRepo)
      label(:Doc)
    end

    multitenancy do
      strategy(:context)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:title, :string, public?: true)
    end

    actions do
      default_accept([:title])
      defaults([:read, :create])
    end
  end

  # Backward-compat: plain, no-multitenancy resource.
  defmodule Plain do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:itest_bulk_plain)
      repo(AshAge.TestRepo)
      label(:Plain)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string, public?: true)
      attribute(:status, :string, default: "new", public?: true)
      attribute(:title, :string, public?: true)
    end

    identities do
      identity(:name, [:name])
    end

    actions do
      default_accept([:name, :status, :title])
      defaults([:read, :create])
    end
  end

  @tenant_a "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"

  test "an invalid parameter in any property group prevents every write" do
    with_graph(:itest_bulk_item, fn ->
      entries =
        Enum.map(
          [%{idx: 1}, %{idx: 2, meta: %{"blob" => <<255>>}}],
          &Ash.Changeset.for_create(Item, :create, &1)
        )

      statements =
        capture_sql(fn ->
          assert {:error, %Ash.Error.Changes.InvalidAttribute{field: :meta, value: nil}} =
                   AshAge.DataLayer.bulk_create(Item, entries, %{})
        end)

      assert statements == []
    end)
  end

  # ------------------------------------------------------------------
  # :context tenant-graph teardown. Registered at `setup_all` scope (NOT the
  # per-test `setup`), exactly as multitenancy_context_test.exs: `drop_graph`
  # needs an ACCESS EXCLUSIVE lock the still-open per-test Sandbox owner
  # transaction would hold, so the drop is deferred until every per-test owner
  # transaction is gone. Graph DDL is not rolled back by the Sandbox, so the
  # unboxed drop is what cleans up.
  # ------------------------------------------------------------------
  setup_all do
    graph_a = AshAge.tenant_graph(Doc, @tenant_a)

    on_exit(fn ->
      SQL.Sandbox.unboxed_run(AshAge.TestRepo, fn ->
        SQL.query!(AshAge.TestRepo, "SELECT ag_catalog.drop_graph('#{graph_a}', true)", [])
      end)
    end)

    :ok
  end

  # Records map back to changesets by `bulk_create_index`, not by position. A
  # single key-set batch cannot show that (one UNWIND group comes back in order
  # anyway), so the 20 inputs interleave two key-sets: `note` is present on even
  # `idx` and absent on odd `idx`, giving two groups that each hold a
  # non-contiguous subset of 1..20. Correct stamping reassembles 1..20; a broken
  # stamp returns the interleave out of order. The test does not sort the
  # records itself; `sorted?: true` and the stamp are under test.
  test "bulk_create reassembles records across key-set GROUPS in input order (bulk_create_index)" do
    with_graph(
      "itest_bulk_item",
      fn ->
        inputs =
          for i <- 1..20 do
            if rem(i, 2) == 0, do: %{idx: i, note: "n#{i}"}, else: %{idx: i}
          end

        result =
          Ash.bulk_create(inputs, Item, :create, return_records?: true, sorted?: true)

        assert %Ash.BulkResult{status: :success, records: records} = result
        assert length(records) == 20

        # If cross-group reassembly is broken (e.g. constant bulk_create_index),
        # the two groups' non-contiguous subsets interleave out of order here.
        assert Enum.map(records, & &1.idx) == Enum.to_list(1..20)
      end,
      vlabels: ["Item"]
    )
  end

  # ------------------------------------------------------------------
  # Scenario 2: binary round-trip ($age64$ survives UNWIND $rows nesting)
  # ------------------------------------------------------------------
  test "bulk_create round-trips :binary values byte-for-byte ($age64$ survives $rows)" do
    with_graph(
      "itest_bulk_blob",
      fn ->
        # Distinct, non-UTF-8 byte values — the strong test (a raw UTF-8 string
        # could accidentally round-trip even if the $age64$ tagging were broken).
        payloads = %{
          1 => <<0, 255, 16, 128, 1, 250>>,
          2 => <<255, 0, 171>>,
          3 => <<7, 8, 9, 0, 255>>
        }

        inputs = for tag <- 1..3, do: %{tag: tag, payload: payloads[tag]}

        result = Ash.bulk_create(inputs, Blob, :create, return_records?: true, sorted?: true)
        assert %Ash.BulkResult{status: :success, records: records} = result
        assert length(records) == 3

        # Returned records carry the original bytes back through the Ash decode path.
        for rec <- records do
          assert rec.payload == payloads[rec.tag],
                 "bulk-created binary corrupted on return for tag=#{rec.tag}"
        end

        # Independent read-back through Ash proves the STORED value round-trips.
        for read <- Ash.read!(Blob) do
          assert read.payload == payloads[read.tag],
                 "bulk-created binary corrupted in storage for tag=#{read.tag}"
        end

        # And prove the stored property is the $age64$-tagged form (not raw bytes
        # or an untagged base64) — the tag is what makes the byte-safe round-trip
        # deterministic. Read the raw vertex property via Cypher.
        {:ok, %{rows: rows}} =
          cypher_query("itest_bulk_blob", "MATCH (n:Blob) RETURN n")

        for [vtext] <- rows do
          props = vtext |> Agtype.decode() |> Map.fetch!(:properties)
          stored = Map.fetch!(props, "payload")

          assert is_binary(stored) and String.starts_with?(stored, "$age64$"),
                 "stored :binary property is not $age64$-tagged: #{inspect(stored)}"
        end
      end,
      vlabels: ["Blob"]
    )
  end

  # ------------------------------------------------------------------
  # Scenario 3: sparse keys — omitted optional attr stores NO property
  # ------------------------------------------------------------------
  test "bulk_create with sparse keys stores no property for omitted attrs (no null-fill)" do
    with_graph(
      "itest_bulk_item",
      fn ->
        # Row idx=2 OMITS :note entirely; idx=1 and idx=3 set it. Distinct key-sets
        # ⇒ two UNWIND groups ⇒ row 2 must have no `note` property at all.
        inputs = [
          %{idx: 1, note: "has-note"},
          %{idx: 2},
          %{idx: 3, note: "has-note"}
        ]

        result = Ash.bulk_create(inputs, Item, :create, return_records?: true)
        assert %Ash.BulkResult{status: :success, records: records} = result
        assert length(records) == 3

        # Read each vertex's RAW property map via Cypher and inspect key presence —
        # single-create stores an omitted attr as an ABSENT key, and key-set
        # grouping must match that (never `note: null`).
        {:ok, %{rows: rows}} = cypher_query("itest_bulk_item", "MATCH (n:Item) RETURN n")

        by_idx =
          Map.new(rows, fn [vtext] ->
            props = vtext |> Agtype.decode() |> Map.fetch!(:properties)
            {Map.fetch!(props, "idx"), props}
          end)

        assert Map.has_key?(by_idx[1], "note")
        assert Map.has_key?(by_idx[3], "note")

        refute Map.has_key?(by_idx[2], "note"),
               "sparse row stored a `note` property (null-fill): #{inspect(by_idx[2])}"
      end,
      vlabels: ["Item"]
    )
  end

  # ------------------------------------------------------------------
  # Scenario 4a: :context bulk lands in the provisioned tenant graph
  # ------------------------------------------------------------------
  test "bulk_create under a :context tenant lands rows in that tenant's graph" do
    graph_a = AshAge.tenant_graph(Doc, @tenant_a)

    SQL.Sandbox.unboxed_run(AshAge.TestRepo, fn ->
      :ok = AshAge.Migration.provision_tenant(AshAge.TestRepo, graph_a, vlabels: ["Doc"])
    end)

    inputs = for i <- 1..3, do: %{title: "t#{i}"}

    result =
      Ash.bulk_create(inputs, Doc, :create, return_records?: true, tenant: @tenant_a)

    assert %Ash.BulkResult{status: :success, records: records} = result
    assert length(records) == 3

    # Rows are readable through the tenant.
    assert {:ok, read} = Doc |> Ash.Query.for_read(:read) |> Ash.read(tenant: @tenant_a)
    assert Enum.map(read, & &1.title) |> Enum.sort() == ["t1", "t2", "t3"]

    # Independent proof the vertices physically live in the TENANT graph. This
    # raw Cypher targets `graph_a` BY NAME (not via Ash's read path), yet runs on
    # the SAME Sandbox connection the bulk write used — an `unboxed_run` here
    # would check out a fresh connection that cannot see the sandbox
    # transaction's rows and would spuriously read 0.
    {:ok, %{rows: [[count]]}} = cypher_query(graph_a, "MATCH (n:Doc) RETURN count(n)")
    assert Agtype.decode(count) == 3
  end

  # ------------------------------------------------------------------
  # Scenario 4b: nil-:context-tenant bulk FAILS CLOSED (error + zero rows)
  # ------------------------------------------------------------------
  test "bulk_create with a nil :context tenant fails closed and writes nothing" do
    graph_a = AshAge.tenant_graph(Doc, @tenant_a)

    SQL.Sandbox.unboxed_run(AshAge.TestRepo, fn ->
      :ok = AshAge.Migration.provision_tenant(AshAge.TestRepo, graph_a, vlabels: ["Doc"])
    end)

    inputs = for i <- 1..3, do: %{title: "leak#{i}"}

    # No tenant ⇒ write_graph/2 returns {:error, :tenant_required} ⇒ CreateFailed.
    # There is no global graph for a :context resource, so this must NOT silently
    # write to a base/wrong graph.
    result = Ash.bulk_create(inputs, Doc, :create, return_records?: true, return_errors?: true)

    refute result.status == :success,
           "nil-:context-tenant bulk did NOT fail closed: #{inspect(result)}"

    # Independently confirm NO rows landed in the tenant graph. Raw Cypher on the
    # SAME Sandbox connection (an `unboxed_run` would read a fresh connection and
    # report 0 vacuously — it could never see a sandboxed leak either). A
    # provisioned tenant graph that stays empty after a fail-closed bulk proves
    # nothing was silently written. (A :context resource has no global/base graph
    # to leak INTO — write_graph/2 rejects nil-tenant before any graph resolves.)
    {:ok, %{rows: [[tenant_count]]}} = cypher_query(graph_a, "MATCH (n:Doc) RETURN count(n)")

    assert Agtype.decode(tenant_count) == 0,
           "nil-tenant bulk leaked #{Agtype.decode(tenant_count)} rows into the tenant graph"
  end

  # ------------------------------------------------------------------
  # Scenario 5: backward-compat — plain resource still bulk-creates
  # ------------------------------------------------------------------
  test "bulk_create on a plain non-multitenant resource works and returns records" do
    with_graph(
      "itest_bulk_plain",
      fn ->
        inputs = for i <- 1..5, do: %{name: "p#{i}"}

        result = Ash.bulk_create(inputs, Plain, :create, return_records?: true, sorted?: true)
        assert %Ash.BulkResult{status: :success, records: records} = result
        assert length(records) == 5
        assert Enum.map(records, & &1.name) == ["p1", "p2", "p3", "p4", "p5"]

        # And the rows are readable back.
        assert {:ok, read} = Plain |> Ash.Query.for_read(:read) |> Ash.read()
        assert length(read) == 5
      end,
      vlabels: ["Plain"]
    )
  end

  # ------------------------------------------------------------------
  # Scenario 6: a MIXED-tenant :context batch fails closed.
  # bulk_graph/2 resolved the whole batch's graph off the FIRST changeset
  # (trusting Ash's tenant batching with no defensive check) — a hand-built
  # mixed batch would silently write every row to the first tenant's graph.
  # The data layer now asserts every changeset resolves the same write graph.
  # ------------------------------------------------------------------
  test ":context bulk_create fails closed on a mixed-tenant batch (no silent first-tenant write)" do
    alpha =
      AshAge.Multitenancy.graph_name(Doc, "alpha") |> AshAge.Migration.validate_identifier!()

    beta = AshAge.Multitenancy.graph_name(Doc, "beta") |> AshAge.Migration.validate_identifier!()

    # Two tenant graphs, provisioned + torn down together (nested with_graph
    # leaked a graph when the body failed mid-run).
    SQL.Sandbox.unboxed_run(AshAge.TestRepo, fn ->
      exec(~s|SELECT ag_catalog.create_graph('#{alpha}')|)
      exec(~s|SELECT ag_catalog.create_graph('#{beta}')|)

      try do
        a =
          Doc
          |> Ash.Changeset.for_create(:create, %{title: "a"})
          |> Ash.Changeset.set_tenant("alpha")

        b =
          Doc
          |> Ash.Changeset.for_create(:create, %{title: "b"})
          |> Ash.Changeset.set_tenant("beta")

        # opts is a MAP (the callback Map.get's it) — [] would BadMapError past
        # the guard instead of demonstrating the first-tenant write.
        assert {:error, %AshAge.Errors.CreateFailed{}} =
                 AshAge.DataLayer.bulk_create(Doc, [a, b], %{})

        # Nothing landed in EITHER tenant's graph.
        count = fn graph ->
          {:ok, [%{c: n}]} =
            AshAge.cypher(AshAge.TestRepo, graph, "MATCH (n:Doc) RETURN count(n) AS c", %{},
              c: :agtype
            )

          n
        end

        assert count.(alpha) == 0
        assert count.(beta) == 0
      after
        exec(~s|SELECT ag_catalog.drop_graph('#{alpha}', true)|)
        exec(~s|SELECT ag_catalog.drop_graph('#{beta}', true)|)
      end
    end)
  end

  test "bulk upsert returns inserted, updated, and skipped records in input order" do
    with_graph(:itest_bulk_plain, fn ->
      editable = Ash.create!(Plain, %{name: "editable", status: "open", title: "old"})
      locked = Ash.create!(Plain, %{name: "locked", status: "locked", title: "old"})

      inputs = [
        %{name: "locked", title: "discarded"},
        %{name: "insert", title: "inserted"},
        %{name: "editable", status: "discarded", title: "updated"}
      ]

      assert %Ash.BulkResult{status: :success, records: [skipped, inserted, updated]} =
               Ash.bulk_create(inputs, Plain, :create,
                 upsert?: true,
                 upsert_identity: :name,
                 upsert_fields: [:title],
                 upsert_condition: [status: "open"],
                 return_skipped_upsert?: true,
                 return_records?: true,
                 sorted?: true
               )

      assert skipped.id == locked.id
      assert skipped.title == "old"
      assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
      assert inserted.name == "insert"
      assert inserted.title == "inserted"
      assert updated.id == editable.id
      assert updated.status == "open"
      assert updated.title == "updated"
      assert length(Ash.read!(Plain)) == 3
    end)
  end

  test "bulk upsert omits skipped conflicts unless requested" do
    with_graph(:itest_bulk_plain, fn ->
      locked = Ash.create!(Plain, %{name: "locked", title: "old"})
      inputs = [%{name: "locked", title: "discarded"}, %{name: "insert", title: "saved"}]

      assert %Ash.BulkResult{status: :success, records: [%{name: "insert"}]} =
               Ash.bulk_create(inputs, Plain, :create,
                 upsert?: true,
                 upsert_identity: :name,
                 upsert_fields: [:title],
                 upsert_condition: false,
                 return_records?: true
               )

      assert %{title: "old"} = Ash.get!(Plain, locked.id)
    end)
  end

  test "bulk_create persists values passed separately from the SQL statement" do
    name = Ash.UUID.generate()

    statements =
      with_graph(
        "itest_bulk_plain",
        fn ->
          statements =
            capture_sql(fn ->
              assert %Ash.BulkResult{status: :success} =
                       Ash.bulk_create([%{name: name}], Plain, :create, return_records?: false)
            end)

          assert {:ok, [%Plain{name: ^name}]} = Ash.read(Plain)
          statements
        end,
        vlabels: ["Plain"]
      )

    assert [sql] = Enum.filter(statements, &String.contains?(&1, "UNWIND"))
    assert sql =~ "UNWIND $rows AS row"
    assert sql =~ "$$, $1) AS"
    refute sql =~ name
  end
end
