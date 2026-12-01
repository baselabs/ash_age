# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.PolicyAtomicUpdateTest do
  use AshAge.DataCase, async: false
  @moduletag :integration

  alias Ash.Query.Operator.Basic.Plus
  alias Ash.Query.Ref
  alias Ash.Resource.Info, as: ResourceInfo

  defmodule PolicyWidget do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer,
      authorizers: [Ash.Policy.Authorizer]

    age do
      graph :itest_policy_atomic
      repo AshAge.TestRepo
      label :PolicyWidget
    end

    attributes do
      uuid_primary_key :id
      attribute :public, :boolean, allow_nil?: false, public?: true
      attribute :count, :integer, allow_nil?: false, public?: true
    end

    policies do
      policy action_type(:create) do
        authorize_if always()
      end

      policy action_type([:read, :update, :destroy]) do
        authorize_if expr(public == true)
      end
    end

    actions do
      default_accept [:public, :count]
      defaults [:read, :create, update: :*]
    end
  end

  defp count_plus(n) do
    attribute = ResourceInfo.attribute(PolicyWidget, :count)
    %Plus{left: %Ref{attribute: attribute}, right: n}
  end

  test "a bulk update with filter authorization changes only authorized records" do
    with_graph(:itest_policy_atomic, fn ->
      actor = %{id: Ash.UUID.generate()}

      # Create WITHOUT authorize? so the private row (policy would block it) exists.
      {:ok, pub} = Ash.create(PolicyWidget, %{public: true, count: 1})
      {:ok, priv} = Ash.create(PolicyWidget, %{public: false, count: 1})

      result =
        Ash.bulk_update(
          PolicyWidget,
          :update,
          %{},
          strategy: [:atomic],
          atomic_update: %{count: count_plus(1)},
          actor: actor,
          authorize?: true,
          return_records?: true
        )

      assert %Ash.BulkResult{status: :success, error_count: 0} = result

      # The public row was updated (authorized by the policy filter), the private
      # row was NOT (the policy filter `public == true` excluded it). Read back
      # with authorize?: false so we can see both rows regardless of policy
      # (Ash.Policy scopes reads on an authorized resource even by default).
      by_id =
        PolicyWidget |> Ash.read!(authorize?: false) |> Map.new(&{&1.id, &1.count})

      assert by_id[pub.id] == 2
      assert by_id[priv.id] == 1
    end)
  end

  test "a record update authorizes before applying its expression" do
    with_graph(:itest_policy_atomic, fn ->
      actor = %{id: Ash.UUID.generate()}
      {:ok, pub} = Ash.create(PolicyWidget, %{public: true, count: 5})

      assert {:ok, updated} =
               pub
               |> Ash.Changeset.for_update(:update)
               |> Ash.Changeset.atomic_update(:count, count_plus(1))
               |> Ash.update(actor: actor, authorize?: true)

      assert updated.count == 6
    end)
  end
end
