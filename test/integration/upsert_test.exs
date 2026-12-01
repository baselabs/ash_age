# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.UpsertTest do
  use AshAge.DataCase, async: false
  @moduletag :integration

  import Ash.Expr

  alias Ash.Error.Changes.StaleRecord
  alias Ecto.Adapters.SQL.Sandbox

  defmodule User do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph :itest_upsert
      repo AshAge.TestRepo
      label :User
    end

    attributes do
      uuid_primary_key :id
      attribute :email, :string, allow_nil?: false, public?: true
      attribute :name, :string, public?: true
      attribute :status, :string, default: "new", public?: true
      attribute :active, :boolean, default: true, public?: true
      attribute :code, :string, public?: true
      attribute :revision, :integer, default: 0, update_default: 1, public?: true
    end

    identities do
      identity :email, [:email]
      identity :active_email, [:email], where: expr(active == true)
      identity :code, [:code], nils_distinct?: false
    end

    actions do
      default_accept [:email, :name, :status, :active, :code, :revision]
      defaults [:read]

      create :create do
        upsert? true
        upsert_identity :email
      end

      create :seed
    end
  end

  defmodule TenantUser do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    multitenancy do
      strategy(:attribute)
      attribute(:org_id)
    end

    age do
      graph :itest_upsert_tenant
      repo AshAge.TestRepo
      label :TenantUser
    end

    attributes do
      attribute :org_id, :string, primary_key?: true, allow_nil?: false, public?: true
      uuid_primary_key :id
      attribute :email, :string, allow_nil?: false, public?: true
      attribute :name, :string, public?: true
    end

    identities do
      identity :email, [:email]
    end

    actions do
      default_accept [:email, :name]
      defaults [:read]

      create :create do
        accept [:email, :name]
        upsert? true
        upsert_identity :email
      end

      create :seed do
        accept [:email, :name]
      end
    end
  end

  test "writes only the requested conflict fields and the update defaults" do
    with_graph(:itest_upsert, fn ->
      stored = Ash.create!(User, %{email: "fields", status: "stored"}, action: :seed)
      incoming = %{email: "fields", status: "supplied", name: "first"}

      assert %{id: id, status: "stored", name: "first", revision: 0} =
               Ash.create!(User, incoming,
                 upsert_fields: [:name],
                 touch_update_defaults?: false
               )

      assert id == stored.id

      assert %{id: ^id, status: "stored", name: "second", revision: 1} =
               Ash.create!(User, %{email: "fields", name: "second"})
    end)
  end

  test "a false conflict condition skips the update and can return the stored record" do
    with_graph(:itest_upsert, fn ->
      stored = Ash.create!(User, %{email: "condition", name: "before"}, action: :seed)
      attrs = %{email: "condition", name: "after"}

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               Ash.create(User, attrs, upsert_condition: false)

      assert Enum.any?(errors, &match?(%StaleRecord{}, &1))

      skipped = Ash.create!(User, attrs, upsert_condition: false, return_skipped_upsert?: true)
      assert skipped.id == stored.id
      assert skipped.name == "before"
      assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
      assert [%{name: "before"}] = Ash.read!(User)
    end)
  end

  test "a partial identity matches only when both the incoming and stored vertex qualify" do
    with_graph(:itest_upsert, fn ->
      inactive = Ash.create!(User, %{email: "partial", active: false}, action: :seed)
      opts = [action: :seed, upsert?: true, upsert_identity: :active_email]
      active = Ash.create!(User, %{email: "partial", name: "first"}, opts)
      assert active.id != inactive.id

      assert %{id: id, name: "updated"} =
               Ash.create!(User, %{email: "partial", name: "updated"}, opts)

      assert id == active.id

      outside = Ash.create!(User, %{email: "partial", active: false, name: "outside"}, opts)
      assert outside.id not in [inactive.id, active.id]
      assert length(Ash.read!(User)) == 3
    end)
  end

  test "a conflict condition can compare the stored and incoming values" do
    with_graph(:itest_upsert, fn ->
      stored = Ash.create!(User, %{email: "compare", name: "before"}, action: :seed)

      opts = [
        upsert_condition: expr(name != upsert_conflict(:name)),
        return_skipped_upsert?: true
      ]

      unchanged = Ash.create!(User, %{email: "compare", name: "before"}, opts)
      updated = Ash.create!(User, %{email: "compare", name: "after"}, opts)

      assert unchanged.id == stored.id
      assert Ash.Resource.get_metadata(unchanged, :upsert_skipped)
      assert updated.id == stored.id
      assert updated.name == "after"
    end)
  end

  test "a nil key conflicts when the identity declares nils are not distinct" do
    with_graph(:itest_upsert, fn ->
      opts = [action: :seed, upsert?: true, upsert_identity: :code]
      stored = Ash.create!(User, %{email: "first"}, opts)
      updated = Ash.create!(User, %{email: "second"}, opts)

      assert updated.id == stored.id
      assert [%{email: "second"}] = Ash.read!(User)
    end)
  end

  test "concurrent upserts of one identity return the same vertex" do
    with_graph(
      :itest_upsert,
      fn ->
        parent = self()
        first = start_upsert(parent, "first")

        assert_receive {:upsert_backend, "first", first_pid}, 5_000
        assert_receive {:upsert_written, first_id}, 5_000

        second = start_upsert(parent, "second")

        try do
          assert_receive {:upsert_backend, "second", second_pid}, 5_000
          assert wait_for_blocker(first_pid, second_pid, 100)
        after
          send(first.pid, :commit)
        end

        assert {:ok, %{id: ^first_id}} = Task.await(first, 5_000)
        assert {:ok, %{id: ^first_id}} = Task.await(second, 5_000)
        assert [%{id: ^first_id, name: "second"}] = Ash.read!(User)
      end,
      vlabels: ["User"]
    )
  end

  describe "basic upsert (non-multitenant)" do
    test "upsert creates when the identity is absent" do
      with_graph(:itest_upsert, fn ->
        assert {:ok, %User{id: id, email: "a@x"}} =
                 User
                 |> Ash.Changeset.for_create(:create, %{email: "a@x", name: "A"})
                 |> Ash.create(upsert?: true, upsert_identity: :email)

        assert [^id] = ids(User)
      end)
    end

    test "upsert updates when the identity is present (same id, new attrs)" do
      with_graph(:itest_upsert, fn ->
        {:ok, %User{id: id}} =
          User
          |> Ash.Changeset.for_create(:create, %{email: "a@x", name: "A"})
          |> Ash.create(upsert?: true, upsert_identity: :email)

        assert {:ok, %User{id: ^id, name: "A2"}} =
                 User
                 |> Ash.Changeset.for_create(:create, %{email: "a@x", name: "A2"})
                 |> Ash.create(upsert?: true, upsert_identity: :email)

        # Exactly one row — no duplicate vertex.
        assert [^id] = ids(User)
      end)
    end

    test "upsert is idempotent across repeated calls" do
      with_graph(:itest_upsert, fn ->
        for _ <- 1..4 do
          {:ok, %User{}} =
            User
            |> Ash.Changeset.for_create(:create, %{email: "a@x", name: "A"})
            |> Ash.create(upsert?: true, upsert_identity: :email)
        end

        assert length(ids(User)) == 1
      end)
    end
  end

  describe "cross-tenant isolation" do
    test "tenant-B upsert of an email that exists in tenant A CREATES in B, leaves A untouched" do
      with_graph(:itest_upsert_tenant, fn ->
        org_a = "org-a"
        org_b = "org-b"

        # Tenant A owns email a@x.
        {:ok, %TenantUser{id: a_id} = a_row} =
          TenantUser
          |> Ash.Changeset.for_create(:seed, %{email: "a@x", name: "from-A"})
          |> Ash.create(tenant: org_a)

        # Tenant B upserts the SAME email. A correct existence MATCH (identity
        # AND org_id=B) excludes A's row → CREATE in B. A buggy unscoped match
        # (identity only) would STEAL A's row (rewrite org_id B→A's row).
        assert {:ok, %TenantUser{id: b_id, org_id: ^org_b}} =
                 TenantUser
                 |> Ash.Changeset.for_create(:create, %{email: "a@x", name: "from-B"})
                 |> Ash.create(tenant: org_b)

        # Binding assertion: A's row is UNCHANGED. Compare data fields (not the
        # whole struct — a freshly-loaded record carries :loaded meta, the seed
        # carried :built, so struct equality is too strict). A stolen row would
        # show a changed id/name/org_id here.
        refute a_id == b_id

        assert {:ok, [a_after]} =
                 TenantUser |> Ash.Query.for_read(:read) |> Ash.read(tenant: org_a)

        assert a_after.id == a_row.id
        assert a_after.name == "from-A"
        assert a_after.org_id == org_a
      end)
    end

    test "tenant-A upsert UPDATE branch leaves a cross-tenant duplicate (B's row) untouched" do
      # An external write can leave both tenants with the same email.
      with_graph(:itest_upsert_tenant, fn ->
        org_a = "org-a"
        org_b = "org-b"
        b_id = Ash.UUID.generate()

        {:ok, %TenantUser{id: a_id}} =
          TenantUser
          |> Ash.Changeset.for_create(:seed, %{email: "a@x", name: "A-orig"})
          |> Ash.create(tenant: org_a)

        # Raw-seed B's same-email duplicate, bypassing Ash's identity check.
        assert {:ok, _} =
                 cypher_query(
                   :itest_upsert_tenant,
                   "CREATE (n:TenantUser) SET n.org_id = $org_id, n.id = $id, " <>
                     "n.email = $email, n.name = $name RETURN n",
                   %{"org_id" => org_b, "id" => b_id, "email" => "a@x", "name" => "B-orig"}
                 )

        # Tenant A upserts — existence (email AND org_id=A) sees only A's row → c=1
        # → UPDATE branch. The update-branch WHERE must AND org_id=A so the SET
        # touches ONLY A's row, not B's same-email duplicate.
        assert {:ok, %TenantUser{id: ^a_id}} =
                 TenantUser
                 |> Ash.Changeset.for_create(:create, %{email: "a@x", name: "A-new"})
                 |> Ash.create(tenant: org_a)

        # A's row updated in place.
        assert {:ok, [a_after]} =
                 TenantUser |> Ash.Query.for_read(:read) |> Ash.read(tenant: org_a)

        assert a_after.id == a_id
        assert a_after.name == "A-new"

        # B's row UNCHANGED — the binding assertion. A buggy identity-only WHERE
        # would have SET B's name to "A-new". Re-read under B and assert the
        # original name + org + id survive.
        assert {:ok, [b_after]} =
                 TenantUser |> Ash.Query.for_read(:read) |> Ash.read(tenant: org_b)

        assert b_after.id == b_id
        assert b_after.name == "B-orig"
        assert b_after.org_id == org_b
      end)
    end
  end

  # A global identity detects conflicts across tenants.
  defmodule GlobalUser do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    multitenancy do
      strategy(:attribute)
      attribute(:org_id)
    end

    age do
      graph :itest_upsert_global
      repo AshAge.TestRepo
      label :GlobalUser
    end

    attributes do
      attribute :org_id, :string, primary_key?: true, allow_nil?: false, public?: true
      uuid_primary_key :id
      attribute :email, :string, allow_nil?: false, public?: true
      attribute :name, :string, public?: true
    end

    identities do
      identity(:email, [:email], all_tenants?: true)
    end

    actions do
      default_accept [:email, :name]
      defaults [:read]

      create :create do
        accept [:email, :name]
        upsert? true
        upsert_identity :email
      end

      create :seed do
        accept [:email, :name]
      end
    end
  end

  describe "global identity" do
    test "a conflict in another tenant prevents an insert and keeps the stored row private" do
      with_graph(:itest_upsert_global, fn ->
        org_a = "org-a"
        org_b = "org-b"

        # Tenant A owns the global email.
        {:ok, %GlobalUser{id: a_id}} =
          GlobalUser
          |> Ash.Changeset.for_create(:seed, %{email: "g@x", name: "A"})
          |> Ash.create(tenant: org_a)

        assert {:error, %Ash.Error.Invalid{errors: errors}} =
                 GlobalUser
                 |> Ash.Changeset.for_create(:create, %{email: "g@x", name: "B"})
                 |> Ash.create(tenant: org_b, return_skipped_upsert?: true)

        assert Enum.any?(errors, &match?(%StaleRecord{}, &1))

        assert {:ok, [a_after]} =
                 GlobalUser |> Ash.Query.for_read(:read) |> Ash.read(tenant: org_a)

        assert a_after.id == a_id
        assert a_after.name == "A"

        assert {:ok, []} = GlobalUser |> Ash.Query.for_read(:read) |> Ash.read(tenant: org_b)
      end)
    end
  end

  defp start_upsert(parent, name) do
    Task.async(fn ->
      Sandbox.unboxed_run(TestRepo, fn ->
        TestRepo.transaction(fn ->
          %{rows: [[pid]]} = exec("SELECT pg_backend_pid()")
          send(parent, {:upsert_backend, name, pid})
          record = Ash.create!(User, %{email: "shared", name: name})
          if name == "first", do: hold_upsert(parent, record)
          record
        end)
      end)
    end)
  end

  defp hold_upsert(parent, record) do
    send(parent, {:upsert_written, record.id})

    receive do
      :commit -> :ok
    after
      10_000 -> raise "upsert transaction did not receive its commit signal"
    end
  end

  defp wait_for_blocker(_first, _second, 0), do: false

  defp wait_for_blocker(first, second, attempts) do
    case exec("SELECT $1::int = ANY(pg_blocking_pids($2::int))", [first, second]) do
      %{rows: [[true]]} ->
        true

      %{rows: [[false]]} ->
        Process.sleep(10)
        wait_for_blocker(first, second, attempts - 1)
    end
  end

  defp ids(resource) do
    resource |> Ash.read!() |> Enum.map(& &1.id)
  end
end
