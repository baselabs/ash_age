# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.RlsTraverseTest do
  @moduledoc false
  use AshAge.DataCase, async: false
  import AshAge.RlsRoleHelper
  @moduletag :integration

  defmodule Tenant do
    @moduledoc false
    defstruct [:id]

    defimpl Ash.ToTenant do
      def to_tenant(%{id: id}, _resource), do: "org_#{id}"
    end
  end

  defmodule TNode do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:itest_rls_traverse)
      repo(AshAge.TestRepo)
      label(:TNode)
      rls_guc("ash_age.tenant_id")
    end

    multitenancy do
      strategy(:attribute)
      attribute(:tenant_id)
      parse_attribute({__MODULE__, :parse_tenant, []})
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:tenant_id, :integer, source: :organization, allow_nil?: false, public?: true)
      attribute(:name, :string, public?: true)
    end

    def parse_tenant("org_" <> id), do: String.to_integer(id)

    relationships do
      has_many :reachable, __MODULE__ do
        public?(true)

        manual(
          {AshAge.ManualRelationships.Traverse,
           edge_label: :LINK, direction: :outgoing, max_depth: 3, min_depth: 1}
        )
      end
    end

    actions do
      default_accept([:name])
      defaults([:read, :create, :update, :destroy])
    end
  end

  @role "ash_age_rls_traverse_role"
  @t1 "org_7"
  @t2 "org_8"

  test "traversal and RLS use the parsed discriminator and its physical property" do
    with_graph(
      "itest_rls_traverse",
      fn ->
        {:ok, a} = create(TNode, %{name: "a"}, @t1)
        {:ok, b} = create(TNode, %{name: "b"}, @t1)
        {:ok, x} = create(TNode, %{name: "x"}, @t2)

        assert a.tenant_id == 7
        assert x.tenant_id == 8

        # a(t1) -> b(t1): in-tenant edge.  a(t1) -> x(t2): OUT-OF-BAND cross-tenant edge.
        link(a.id, b.id)
        link(a.id, x.id)

        # Enable RLS via the resource-derived helper (also covers enable_tenant_rls/2).
        :ok = AshAge.Migration.enable_tenant_rls(TestRepo, TNode)
        create_role(@role, "itest_rls_traverse")

        try do
          {:ok, names} =
            in_role_txn(@role, fn ->
              tenant = %Tenant{id: 7}
              assert %{name: "a", tenant_id: 7} = Ash.get!(TNode, a.id, tenant: tenant)
              {:ok, [loaded]} = Ash.load([a], :reachable, tenant: tenant)
              loaded.reachable |> Enum.map(& &1.name) |> Enum.sort()
            end)

          # b (in-tenant) reached — positive control that the traversal runs under
          # the role; x (cross-tenant) never surfaces — fail-closed under RLS+role.
          assert names == ["b"]
        after
          reset_role(@role)
        end
      end,
      vlabels: ["TNode"],
      elabels: ["LINK"]
    )
  end

  defp create(resource, attrs, tenant) do
    resource |> Ash.Changeset.for_create(:create, attrs, tenant: tenant) |> Ash.create()
  end

  defp link(from_id, to_id) do
    {:ok, _} =
      cypher_query(
        "itest_rls_traverse",
        "MATCH (x:TNode {id: $from}), (y:TNode {id: $to}) CREATE (x)-[:LINK]->(y) RETURN 1",
        %{"from" => from_id, "to" => to_id}
      )
  end
end
