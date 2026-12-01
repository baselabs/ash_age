# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.AtomicValidationTest do
  use AshAge.DataCase, async: false
  @moduletag :integration

  alias Ash.Query.Ref
  alias Ash.Resource.Info, as: ResourceInfo

  defmodule ValidatedCounter do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph :itest_closeout_b1_e2e
      repo AshAge.TestRepo
      label :ValidatedCounter
    end

    attributes do
      uuid_primary_key :id
      attribute :count, :integer, allow_nil?: false, public?: true
      attribute :optional_count, :integer, public?: true
    end

    actions do
      default_accept [:count]
      defaults [:read, :create]

      update :update do
        require_atomic? false
        accept [:count]
        validate compare(:count, greater_than_or_equal_to: 0)
      end

      update :copy_count do
        require_atomic? false
        accept []
      end
    end
  end

  test "an invalid value is rejected and the stored value is unchanged" do
    with_graph(:itest_closeout_b1_e2e, fn ->
      {:ok, c} = Ash.create(ValidatedCounter, %{count: 5})

      result = c |> Ash.Changeset.for_update(:update, %{count: -1}) |> Ash.update()

      assert {:error, %Ash.Error.Invalid{}} = result
      assert Ash.get!(ValidatedCounter, c.id).count == 5
    end)
  end

  test "a valid value passes validation and is written" do
    with_graph(:itest_closeout_b1_e2e, fn ->
      {:ok, c} = Ash.create(ValidatedCounter, %{count: 5})

      assert {:ok, updated} = c |> Ash.Changeset.for_update(:update, %{count: 7}) |> Ash.update()
      assert updated.count == 7
    end)
  end

  test "a potentially nil expression cannot overwrite a required property" do
    with_graph(:itest_closeout_b1_e2e, fn ->
      counter = Ash.create!(ValidatedCounter, %{count: 5})
      optional_count = ResourceInfo.attribute(ValidatedCounter, :optional_count)

      assert {:error, %Ash.Error.Invalid{}} =
               counter
               |> Ash.Changeset.for_update(:copy_count)
               |> Ash.Changeset.atomic_update(:count, %Ref{attribute: optional_count})
               |> Ash.update()

      assert Ash.get!(ValidatedCounter, counter.id).count == 5
    end)
  end
end
