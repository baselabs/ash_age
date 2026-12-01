# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.BackwardCompatTest do
  @moduledoc """
  Resources without multitenancy read and write their configured graph. Untagged
  binary properties written externally remain readable, while binary filters
  match the tagged representation.
  """
  use AshAge.DataCase, async: false
  @moduletag :integration

  require Ash.Query

  alias AshAge.DataLayer.Info
  alias AshAge.Query
  alias AshAge.Query.Filter

  alias Ash.Query.Operator.Eq
  alias Ash.Query.Ref

  defmodule Plain do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:itest_s3_plain)
      repo(AshAge.TestRepo)
      label(:Plain)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string, public?: true)
    end

    actions do
      default_accept([:name])
      defaults([:read, :create, :update, :destroy])
    end
  end

  test "no-multitenancy resource uses the base graph and full CRUD works" do
    # write_graph resolves the base graph regardless of any tenant.
    assert AshAge.DataLayer.write_graph(Plain, %{to_tenant: "irrelevant"}) ==
             {:ok, :itest_s3_plain}

    with_graph(
      "itest_s3_plain",
      fn ->
        {:ok, p} = Plain |> Ash.Changeset.for_create(:create, %{name: "x"}) |> Ash.create()
        assert {:ok, [got]} = Plain |> Ash.Query.for_read(:read) |> Ash.read()
        assert got.id == p.id

        {:ok, p2} = p |> Ash.Changeset.for_update(:update, %{name: "y"}) |> Ash.update()
        assert p2.name == "y"

        :ok = p2 |> Ash.Changeset.for_destroy(:destroy, %{}) |> Ash.destroy()
        assert {:ok, []} = Plain |> Ash.Query.for_read(:read) |> Ash.read()
      end,
      vlabels: ["Plain"]
    )
  end

  test "a resource without rls_guc behaves identically (RLS off = with_rls pass-through)" do
    assert Info.rls_guc(Plain) == nil

    with_graph(
      "itest_s3_plain",
      fn ->
        {:ok, p} = Plain |> Ash.Changeset.for_create(:create, %{name: "x"}) |> Ash.create()
        assert {:ok, [got]} = Plain |> Ash.Query.for_read(:read) |> Ash.read()
        assert got.id == p.id

        {:ok, p2} = p |> Ash.Changeset.for_update(:update, %{name: "y"}) |> Ash.update()
        assert p2.name == "y"

        :ok = p2 |> Ash.Changeset.for_destroy(:destroy, %{}) |> Ash.destroy()
        assert {:ok, []} = Plain |> Ash.Query.for_read(:read) |> Ash.read()
      end,
      vlabels: ["Plain"]
    )
  end

  test "destroying an absent row returns StaleRecord without multitenancy" do
    with_graph(
      "itest_s3_plain",
      fn ->
        {:ok, p} = Plain |> Ash.Changeset.for_create(:create, %{name: "x"}) |> Ash.create()
        :ok = p |> Ash.Changeset.for_destroy(:destroy, %{}) |> Ash.destroy()

        assert {:error, err} = p |> Ash.Changeset.for_destroy(:destroy, %{}) |> Ash.destroy()

        assert Enum.any?(
                 List.wrap(Map.get(err, :errors, [err])),
                 &match?(%Ash.Error.Changes.StaleRecord{}, &1)
               ),
               "expected StaleRecord for a 0-row destroy, got: #{inspect(err)}"
      end,
      vlabels: ["Plain"]
    )
  end

  test "string filter parameters remain untagged" do
    {:ok, query, clause} =
      Filter.translate(
        %Eq{
          left: %Ref{attribute: %{name: :name, type: Ash.Type.String, constraints: []}},
          right: "x"
        },
        %Query{resource: Plain, graph: :g, label: :Plain, repo: TestRepo, params: %{}}
      )

    assert clause == "n.`name` = $param1"
    assert query.params == %{"param1" => "x"}
  end

  defmodule LegacyBlob do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:itest_s7_legacy)
      repo(AshAge.TestRepo)
      label(:LegacyBlob)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:payload, :binary, public?: true)
    end

    actions do
      default_accept([:payload])
      defaults([:read, :create])
    end
  end

  test "externally written untagged binary values can be loaded but cannot be matched" do
    legacy_value = "not-tagged-utf8-safe"

    with_graph(
      "itest_s7_legacy",
      fn ->
        # simulate an external writer: raw property value, no $age64$ tag
        {:ok, _} =
          cypher_query(
            "itest_s7_legacy",
            "CREATE (n:LegacyBlob) SET n.id = $id, n.payload = $payload RETURN n",
            %{"id" => Ash.UUID.generate(), "payload" => legacy_value}
          )

        # READ grace: the row comes back with the value verbatim
        assert {:ok, [row]} = Ash.read(LegacyBlob)
        assert row.payload == legacy_value

        # NOT matchable: the eq param is the tagged form; the stored row is raw
        assert {:ok, []} =
                 LegacyBlob |> Ash.Query.filter(payload == ^legacy_value) |> Ash.read()
      end,
      vlabels: ["LegacyBlob"]
    )
  end
end
