# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Changes.DestroyEdgeTest do
  use ExUnit.Case, async: true

  alias AshAge.Changes.DestroyEdge
  alias AshAge.Edge

  defmodule Src do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:de_test)
      repo(AshAge.TestRepo)
      label(:Src)

      edge :rel do
        label(:RELATES)
        destination(Src)
      end
    end

    attributes do
      uuid_primary_key(:id)
    end

    relationships do
      has_many(:rel, __MODULE__, destination_attribute: :id)
    end
  end

  @edge %Edge{name: :rel, label: :RELATES, direction: :outgoing, destination: Src, properties: []}

  test "returns the action record when there are no destinations" do
    record = %Src{id: Ash.UUID.generate()}

    for arguments <- [%{}, %{destination_ids: []}] do
      changeset = %{Ash.Changeset.new(record) | arguments: arguments}

      assert DestroyEdge.run(changeset, record, edge: :rel, to: :destination_ids) ==
               {:ok, record}
    end
  end

  test "builds a parameterized MATCH ... DELETE r RETURN r" do
    {cypher, params} = DestroyEdge.build_destroy(Src, @edge, %{"id" => "s"}, "d", nil)

    assert cypher =~ "MATCH (a:Src)-[r:RELATES]->(b:Src)"
    assert cypher =~ "a.`id` = $src_id AND b.`id` = $dst"
    assert cypher =~ "DELETE r RETURN r"
    assert params == %{"src_id" => "s", "dst" => "d"}
  end

  test ":attribute tenancy scopes both endpoints" do
    {cypher, params} =
      DestroyEdge.build_destroy(Src, @edge, %{"id" => "s"}, "d", {:org_id, :org_id, "t", "t"})

    assert cypher =~ "a.`org_id` = $tenant AND b.`org_id` = $dst_tenant"
    assert params["tenant"] == "t"
  end
end
