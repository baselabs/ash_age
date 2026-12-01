# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.EdgeRedactionTest do
  @moduledoc "Tests error redaction for missing edge destinations and database failures."
  use AshAge.DataCase, async: false
  @moduletag :integration

  alias Ash.Error.Unknown.UnknownError
  alias AshAge.Changes.CreateEdge
  alias Ecto.Adapters.SQL

  @secret "SECRET-since-value"

  # ------------------------------------------------------------------
  # Person declares a friend edge in the shared graph.
  # ------------------------------------------------------------------
  defmodule Person do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:itest_edge_redaction)
      repo(AshAge.TestRepo)
      label(:Person)

      edge :friend do
        label(:FRIEND)
        destination(Person)
        properties([:since])
      end
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string, public?: true)
    end

    relationships do
      has_many(:friend, __MODULE__, destination_attribute: :id)
    end

    actions do
      defaults([:read])

      create :create do
        accept([:name])
      end

      update :add_friend do
        require_atomic?(false)
        argument(:friend_id, :uuid)
        argument(:since, :string)
        change({AshAge.Changes.CreateEdge, edge: :friend, to: :friend_id})
      end
    end
  end

  # ------------------------------------------------------------------
  # Each context tenant has its own graph for self-referential edges
  # plus one that is deliberately NEVER provisioned.
  # ------------------------------------------------------------------
  defmodule CtxNode do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:itest_edge_redaction_ctx)
      repo(AshAge.TestRepo)
      label(:CtxNode)

      edge :link do
        label(:LINK)
        destination(CtxNode)
        properties([:since])
      end
    end

    multitenancy do
      strategy(:context)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string, public?: true)
    end

    relationships do
      has_many(:link, __MODULE__, destination_attribute: :id)
    end

    actions do
      defaults([:read])

      create :create do
        accept([:name])
      end

      update :add_link do
        require_atomic?(false)
        argument(:link_id, :uuid)
        argument(:since, :string)
        change({AshAge.Changes.CreateEdge, edge: :link, to: :link_id})
      end
    end
  end

  @tenant_provisioned "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
  # Never provisioned — its graph does not exist, so the edge MATCH fails closed.
  @tenant_missing "cccccccc-cccc-cccc-cccc-cccccccccccc"

  # Drop the graph after the test transactions release their locks. Graph DDL
  # survives those transactions, so cleanup uses an unboxed connection.
  setup_all do
    graph = AshAge.tenant_graph(CtxNode, @tenant_provisioned)

    on_exit(fn ->
      SQL.Sandbox.unboxed_run(AshAge.TestRepo, fn ->
        SQL.query!(AshAge.TestRepo, "SELECT ag_catalog.drop_graph('#{graph}', true)", [])
      end)
    end)

    :ok
  end

  # ---------------------------------------------------------------------------
  # ---------------------------------------------------------------------------
  test "a missing edge destination error omits its primary key and edge property values" do
    with_graph(
      "itest_edge_redaction",
      fn ->
        {:ok, a} = Person |> Ash.Changeset.for_create(:create, %{name: "a"}) |> Ash.create()
        ghost = Ash.UUID.generate()

        assert {:error, %Ash.Error.Invalid{} = err} =
                 a
                 |> Ash.Changeset.for_update(:add_friend, %{friend_id: ghost, since: @secret})
                 |> Ash.update()

        # It IS the 0-row InvalidRelationship path (not some other failure).
        assert Enum.any?(
                 List.wrap(err.errors),
                 &match?(%Ash.Error.Changes.InvalidRelationship{}, &1)
               ),
               "expected InvalidRelationship for a 0-row edge write, got: #{inspect(err)}"

        message = Exception.message(err)

        # Both the property value and the destination UUID occur in the
        # changeset (a naive "not found: <dst>" message would echo the UUID). Neither surfaces.
        refute message =~ @secret,
               "property value leaked into the surfaced error: #{message}"

        refute message =~ ghost,
               "destination PK leaked into the surfaced error: #{message}"
      end,
      vlabels: ["Person"],
      elabels: ["FRIEND"]
    )
  end

  # ---------------------------------------------------------------------------
  # ---------------------------------------------------------------------------
  test "a failed edge query returns an unknown error without retaining its parameters" do
    graph = AshAge.tenant_graph(CtxNode, @tenant_provisioned)

    SQL.Sandbox.unboxed_run(AshAge.TestRepo, fn ->
      :ok =
        AshAge.Migration.provision_tenant(AshAge.TestRepo, graph,
          vlabels: ["CtxNode"],
          elabels: ["LINK"]
        )
    end)

    # Source and destination exist in the PROVISIONED tenant graph.
    {:ok, a} =
      CtxNode
      |> Ash.Changeset.for_create(:create, %{name: "a"}, tenant: @tenant_provisioned)
      |> Ash.create()

    {:ok, b} =
      CtxNode
      |> Ash.Changeset.for_create(:create, %{name: "b"}, tenant: @tenant_provisioned)
      |> Ash.create()

    changeset =
      Ash.Changeset.for_update(
        a,
        :add_link,
        %{link_id: b.id, since: @secret},
        tenant: @tenant_missing
      )

    assert {:error, %UnknownError{error: "database error"} = error} =
             CreateEdge.run(changeset, a, edge: :link, to: :link_id)

    message = Exception.message(error)
    refute inspect(error) =~ @secret

    # And it leaks nothing: no property value, no source/destination PK, no raw driver content.
    refute message =~ @secret, "property value leaked into the surfaced error: #{message}"
    refute message =~ b.id, "destination PK leaked into the surfaced error: #{message}"
    refute message =~ a.id, "source PK leaked into the surfaced error: #{message}"
    refute message =~ "Postgrex", "raw Postgrex surfaced in the error: #{message}"
    refute message =~ "DETAIL", "a value-bearing DETAIL line surfaced in the error: #{message}"
  end
end
