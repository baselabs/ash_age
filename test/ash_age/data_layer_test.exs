# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayerTest do
  use ExUnit.Case, async: true

  alias Ash.Error.Changes.StaleRecord
  alias Ash.Error.Invalid.TenantRequired
  alias Ash.Error.Query.InvalidFilterValue
  alias Ash.Error.Unknown.UnknownError
  alias AshAge.DataLayer
  alias AshAge.DataLayer.Info
  alias AshAge.Query

  # A struct with NO Jason.Encoder impl, local to this suite: no dependency
  # can implement an encoder for it (deps DO ship impls for stdlib types —
  # an igniter transitive adds Jason.Encoder.Regex).
  defmodule NeverEncoded do
    defstruct [:secret]
  end

  # A resource with NO rls_guc — RLS is off; with_rls/4 must run the fun verbatim.
  defmodule NoRlsResource do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:data_layer_no_rls)
      repo(AshAge.TestRepo)
    end

    attributes do
      uuid_primary_key(:id)
    end
  end

  # An :attribute resource declaring rls_guc — RLS is on; with_rls/4 fails closed on
  # a blank tenant and otherwise sets the GUC inside a transaction. Satisfies the
  # Task-2 verifier (strategy :attribute + real attribute + rls_guc + not global).
  defmodule RlsResource do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:data_layer_rls)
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
  end

  defmodule UnstartedRepo do
    use Ecto.Repo, otp_app: :ash_age, adapter: Ecto.Adapters.Postgres
  end

  defmodule UnavailableResource do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:unavailable_repo)
      repo(UnstartedRepo)
    end

    attributes do
      uuid_primary_key(:id)
    end

    actions do
      defaults([:read, :create])
    end
  end

  test "reads and upsert existence checks return the same error for an unavailable repo" do
    assert {:error, %Ash.Error.Unknown{errors: [%UnknownError{error: "database error"}]}} =
             Ash.read(UnavailableResource)

    changeset = Ash.Changeset.for_create(UnavailableResource, :create, %{})

    assert {:error, %UnknownError{error: "database error"}} =
             DataLayer.upsert(UnavailableResource, changeset, [:id], nil)
  end

  test "RLS transactions return a value-free error for an unavailable repo" do
    assert {:error, %UnknownError{error: "database error"}} =
             AshAge.with_tenant_rls(UnstartedRepo, "ash_age.tenant_id", "org", fn ->
               flunk("transaction must start before the callback runs")
             end)
  end

  test "data-layer context selects the query repo and timeout" do
    query = DataLayer.resource_to_query(NoRlsResource, nil)

    assert {:ok, %{repo: AshAge.TestRepo, timeout: nil}} =
             DataLayer.set_context(NoRlsResource, query, %{})

    context = %{data_layer: %{repo: __MODULE__, timeout: 2_000}}

    assert {:ok, %{repo: __MODULE__, timeout: 2_000}} =
             DataLayer.set_context(NoRlsResource, query, context)
  end

  describe "set_clauses/1" do
    test "builds n.key = $key fragments with parameterized values" do
      assert DataLayer.set_clauses(%{"name" => "x", "age" => 1}) in [
               "n.`name` = $name, n.`age` = $age",
               "n.`age` = $age, n.`name` = $name"
             ]
    end

    test "returns an empty string for no properties" do
      assert DataLayer.set_clauses(%{}) == ""
    end

    test "rejects a property key that is not a valid identifier (injection guard)" do
      assert_raise ArgumentError, ~r/invalid AGE identifier/, fn ->
        DataLayer.set_clauses(%{"name = 1 WITH n MATCH (x) DETACH DELETE x //" => "v"})
      end
    end
  end

  describe "can?/2 composite primary key" do
    test "declares composite-primary-key support (required for composite-PK resources to compile)" do
      assert DataLayer.can?(AshAge.DataLayer, :composite_primary_key)
    end
  end

  describe "pk_match_clause/2" do
    test "single :id key is byte-identical to the legacy hardcoded clause (backward compat)" do
      assert DataLayer.pk_match_clause([{:id, "u1"}], %{}) ==
               {"n.`id` = $match_id", %{"match_id" => "u1"}}
    end

    test "single non-:id key derives the predicate from the actual key name" do
      assert DataLayer.pk_match_clause([{:code, "abc"}], %{}) ==
               {"n.`code` = $match_code", %{"match_code" => "abc"}}
    end

    test "composite key ANDs both predicates with distinct params, declaration order preserved" do
      assert DataLayer.pk_match_clause([{:tenant_id, "t1"}, {:id, "u1"}], %{}) ==
               {"n.`tenant_id` = $match_tenant_id AND n.`id` = $match_id",
                %{"match_tenant_id" => "t1", "match_id" => "u1"}}
    end

    test "renames the match param when it would collide with a reserved (changed-attr) key" do
      assert DataLayer.pk_match_clause([{:id, "u1"}], %{"match_id" => "changed"}) ==
               {"n.`id` = $match_id_", %{"match_id_" => "u1"}}
    end

    test "rejects a primary-key field that is not a valid AGE identifier (injection guard)" do
      assert_raise ArgumentError, ~r/invalid AGE identifier/, fn ->
        DataLayer.pk_match_clause([{String.to_atom("id = 1 //"), "x"}], %{})
      end
    end

    test "raises when the resource declares no primary key (empty match is not valid Cypher)" do
      assert_raise ArgumentError, ~r/requires a primary key/, fn ->
        DataLayer.pk_match_clause([], %{})
      end
    end
  end

  describe "serialize_value/2" do
    test "tags and base64-encodes a :binary value so Jason can encode it (crash fix)" do
      raw = <<0, 255, 16, 128, 1>>
      encoded = DataLayer.serialize_value(raw, :binary)

      assert is_binary(encoded)
      # Self-identifying wire format: the "$age64$" tag marks a value ash_age
      # encoded, so read-back is deterministic — never a guess-decode of legacy
      # or externally-written data. The literal is pinned here on purpose.
      assert encoded == "$age64$" <> Base.encode64(raw)
      # The defect: Jason.encode! raises on the raw binary; the tagged form must not.
      assert is_binary(Jason.encode!(%{"payload" => encoded}))
    end

    test "handles the Ash.Type.Binary module type form as well" do
      raw = <<1, 2, 3>>
      assert DataLayer.serialize_value(raw, Ash.Type.Binary) == "$age64$" <> Base.encode64(raw)
    end

    test "leaves a plaintext :string value untouched (not base64-encoded)" do
      assert DataLayer.serialize_value("hello", :string) == "hello"
    end

    test "serializes datetimes to ISO8601 independent of the declared type" do
      assert DataLayer.serialize_value(~U[2026-06-30 12:00:00Z], :utc_datetime) ==
               "2026-06-30T12:00:00Z"
    end
  end

  describe "with_rls/4 + set_context/3 (RLS enforcement primitive)" do
    test "RLS off (no rls_guc) runs the fun verbatim, wrapped in {:ok, _}" do
      assert {:ok, :ran} =
               DataLayer.with_rls(NoRlsResource, "t1", AshAge.TestRepo, fn -> :ran end)
    end

    test "RLS on + blank tenant fails closed BEFORE running the fun (no DB touch)" do
      for blank <- [nil, ""] do
        assert {:error, :rls_tenant_required} =
                 DataLayer.with_rls(RlsResource, blank, AshAge.TestRepo, fn ->
                   flunk("must not run")
                 end)
      end
    end

    test "unwrap_rls maps the contract to callback results" do
      assert {:ok, :x} = DataLayer.unwrap_rls({:ok, {:ok, :x}}, RlsResource)
      assert :ok == DataLayer.unwrap_rls({:ok, :ok}, RlsResource)

      assert {:error, %TenantRequired{resource: RlsResource}} =
               DataLayer.unwrap_rls({:error, :rls_tenant_required}, RlsResource)
    end

    test "RLS rollback preserves stale records and tenant errors" do
      for error <- [
            StaleRecord.exception(resource: RlsResource, filter: %{id: "[REDACTED]"}),
            TenantRequired.exception(resource: RlsResource)
          ] do
        assert {:error, ^error} = DataLayer.unwrap_rls({:error, error}, RlsResource)
      end
    end

    test "RLS rollback returns an unknown error for unclassified driver failures" do
      for reason <- [
            :rollback,
            %DBConnection.ConnectionError{message: "private connection detail"},
            %Postgrex.Error{postgres: %{code: :insufficient_privilege, detail: "private detail"}}
          ] do
        assert {:error, %UnknownError{error: "database error"}} =
                 DataLayer.unwrap_rls({:error, reason}, RlsResource)
      end
    end

    test "RLS unwrapping classifies driver errors returned by the query" do
      failure = %DBConnection.ConnectionError{message: "private connection detail"}

      assert {:error, %UnknownError{error: "database error"}} =
               DataLayer.unwrap_rls({:ok, {:error, failure}}, RlsResource)
    end

    test "set_context/3 stashes context.private.tenant onto the query" do
      q = %Query{resource: RlsResource, graph: :g, label: :Doc, repo: AshAge.TestRepo}

      assert {:ok, %Query{tenant: "t9"}} =
               DataLayer.set_context(RlsResource, q, %{private: %{tenant: "t9"}})
    end

    test "empty bulk_create batch on an RLS-on resource returns the pre-S6 success (not a fail-closed error)" do
      # An empty batch has zero scoping surface (no DB touch, nothing written), so
      # it must NOT route into with_rls's blank-tenant fail-closed. It short-circuits
      # to the pre-S6 result `:ok` — the same as an RLS-off resource. This path is
      # DB-free (do_bulk_create(_, _, [], _) -> :ok), so no Sandbox is required.
      assert :ok == DataLayer.bulk_create(RlsResource, [], %{})
    end
  end

  describe "sort capability on binary storage (S7)" do
    test "binary storage is not sortable; everything else still is" do
      refute AshAge.DataLayer.can?(nil, {:sort, :binary})
      assert AshAge.DataLayer.can?(nil, {:sort, :string})
      assert AshAge.DataLayer.can?(nil, :sort)
    end
  end

  describe "StaleRecord redaction + binary PK serialization (S7)" do
    test "redacted_filter replaces every PK value with a placeholder" do
      secret = <<0, 255, 7>>

      redacted = AshAge.DataLayer.redacted_filter([{:id, secret}, {:code, "k1"}])

      assert redacted == %{id: "<redacted>", code: "<redacted>"}
      refute inspect(redacted) =~ inspect(secret)
    end
  end

  describe "JSON-encodability pre-check (S7)" do
    test "a :map value holding raw bytes yields the attr name, never the value" do
      secret = <<0, 255, 9>>

      assert {:error, :meta} =
               AshAge.DataLayer.encode_check(%{"name" => "x", "meta" => %{"blob" => secret}})

      assert :ok = AshAge.DataLayer.encode_check(%{"name" => "x", "meta" => %{"k" => "v"}})
    end

    test "a poisoned row in a bulk batch yields the offending attr name (bulk gate seam)" do
      clean = {:cs1, %{"name" => "ok"}}
      poisoned = {:cs2, %{"name" => "x", "meta" => %{"blob" => <<0, 255, 9>>}}}

      assert AshAge.DataLayer.first_encode_failure([clean, poisoned]) == :meta
      assert AshAge.DataLayer.first_encode_failure([clean, clean]) == nil
    end

    test "a struct value (no Jason.Encoder impl) fails closed as the same tuple, never a raise" do
      # NeverEncoded (module level below) is the fixture: a dep may implement
      # Jason.Encoder for a common stdlib type (an igniter transitive ships
      # Jason.Encoder.Regex — caught exactly this brittleness), but nothing can
      # implement it for a struct defined only in this suite.
      # Jason.encode! raises Protocol.UndefinedError (NOT EncodeError) here, with
      # the value inspected into the message — must be redacted the same way
      assert {:error, %InvalidFilterValue{value: nil}} =
               DataLayer.build_and_query(
                 AshAge.TestRepo,
                 :any_graph,
                 "MATCH (n) WHERE n.x = $x RETURN n",
                 %{"x" => %{"r" => %NeverEncoded{secret: "x"}}},
                 :read
               )
    end

    test "build_and_query fails closed on poisoned params before touching the repo" do
      # the Jason raise happens at build time, so no DB is needed: a poisoned
      # param map must come back as a value-free tuple, never a raise
      assert {:error, %InvalidFilterValue{value: nil}} =
               DataLayer.build_and_query(
                 AshAge.TestRepo,
                 :any_graph,
                 "MATCH (n) WHERE n.x = $x RETURN n",
                 %{"x" => %{"blob" => <<0, 255, 9>>}},
                 :read
               )

      assert AshAge.DataLayer.redact_db_error(:params_not_json_encodable) =~ "not JSON-encodable"
    end
  end

  describe "sensitive DSL option (S7)" do
    defmodule Classified do
      use Ash.Resource,
        domain: AshAge.TestDomain,
        validate_domain_inclusion?: false,
        data_layer: AshAge.DataLayer

      age do
        graph(:unit_s7_sens)
        repo(AshAge.TestRepo)
        label(:Classified)
        sensitive([:ssn])
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:ssn, :binary, public?: true)
      end

      actions do
        defaults([:read])
      end
    end

    test "Info.sensitive/1 returns the declared list; defaults to []" do
      assert Info.sensitive(Classified) == [:ssn]
      # any pre-existing test resource without the option
      assert Info.sensitive(NoRlsResource) == []
    end
  end

  describe "run_query/2 fails closed on an untranslatable expression (no silent drop)" do
    test "an expression Ash's build gate never sees is rejected, not silently dropped" do
      # build_where's catch-all used to DROP an untranslatable query.expression,
      # broadening the read (audit finding: the update path eagerly fails closed
      # via scope_to_filter; the read path must too). Ash.Filter.Ago is not an
      # operator this layer can ever translate.
      query = %Query{
        resource: NoRlsResource,
        graph: :data_layer_no_rls,
        label: :NoRls,
        repo: AshAge.TestRepo,
        params: %{},
        expression: %Ash.Filter{
          resource: NoRlsResource,
          expression: %Ash.Query.Function.Ago{arguments: [1, :year]}
        }
      }

      assert {:error, %AshAge.Errors.UnsupportedFilter{}} =
               DataLayer.run_query(query, NoRlsResource)
    end

    test "run_aggregate_query / destroy_query / update_query reject it too (each wiring)" do
      base = %Query{
        resource: NoRlsResource,
        graph: :data_layer_no_rls,
        label: :NoRls,
        repo: AshAge.TestRepo,
        params: %{},
        filters: []
      }

      expr = %Ash.Filter{
        resource: NoRlsResource,
        expression: %Ash.Query.Function.Ago{arguments: [1, :year]}
      }

      assert {:error, %AshAge.Errors.UnsupportedFilter{}} =
               DataLayer.run_aggregate_query(
                 %{base | expression: expr},
                 [%Ash.Query.Aggregate{name: :c, kind: :count}],
                 NoRlsResource
               )

      assert {:error, %AshAge.Errors.UnsupportedFilter{}} =
               DataLayer.destroy_query(%{base | expression: expr}, %{}, NoRlsResource, %{})

      assert {:error, %AshAge.Errors.UnsupportedFilter{}} =
               DataLayer.update_query(%{base | expression: expr}, %{}, NoRlsResource, %{})
    end
  end
end
