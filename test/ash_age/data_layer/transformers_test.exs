# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.TransformersTest do
  @moduledoc """
  Coverage for the age-DSL compile-time transformers: ValidateGraph (graph
  name is a valid AGE identifier), ValidateLabelFormat (label likewise), and
  EnsureLabelled (label defaults to the resource module's short name when not
  configured).
  """
  use ExUnit.Case, async: true

  import Spark.Test, only: [assert_dsl_error: 2, refute_dsl_errors: 1]

  alias AshAge.DataLayer.Info

  defmodule Sourced do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:sourced_attributes)
      repo(AshAge.TestRepo)
      skip([:scratch])
    end

    attributes do
      uuid_primary_key(:id, source: :node_id)
      attribute(:title, :string, source: :param4)
      attribute(:scratch, :string)
    end
  end

  test "persists properties, names, type specs and physical parameter reservations" do
    assert Info.attribute_map(Sourced) == %{id: "node_id", title: "param4"}
    assert Info.property_map(Sourced) == %{"node_id" => :id, "param4" => :title}
    assert %{title: {Ash.Type.String, _}} = Info.attribute_types(Sourced)
    assert Info.parameter_reservations(Sourced) == %{"node_id" => nil, "param4" => nil}

    assert [%{create: ddl}] = AshAge.Identity.indexes(Sourced, :sourced_attributes)
    assert ddl =~ ~s|'"node_id"'|
  end

  test "reports a loaded module with no Ecto.Repo behaviour at the repo declaration" do
    error =
      assert_dsl_error %Spark.Error.DslError{path: [:age, :repo]} do
        defmodule Elixir.AshAge.DataLayer.TransformersTest.InvalidRepo do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:invalid_repo)
            repo(String)
          end

          attributes do
            uuid_primary_key(:id)
          end
        end
      end

    assert error.message =~ "expected an Ecto.Repo module, got String"
    assert :erl_anno.line(error.location) > 0
  end

  test "reports an invalid stored property at the attribute declaration" do
    error =
      assert_raise Spark.Error.DslError, ~r/valid AGE property names/, fn ->
        defmodule Elixir.AshAge.DataLayer.TransformersTest.BadProperty do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:invalid_property)
            repo(AshAge.TestRepo)
          end

          attributes do
            uuid_primary_key(:id)
            attribute(:title, :string, source: :"bad-property")
          end
        end
      end

    assert error.path == [:attributes, :title]
    assert :erl_anno.line(error.location) > 0
  end

  describe "ValidateGraph" do
    test "a graph name that is not a valid AGE identifier fails compilation" do
      error =
        assert_raise Spark.Error.DslError, ~r/Invalid graph name/, fn ->
          defmodule Elixir.AshAge.DataLayer.TransformersTest.BadGraph do
            use Ash.Resource,
              domain: AshAge.TestDomain,
              validate_domain_inclusion?: false,
              data_layer: AshAge.DataLayer

            age do
              graph(:"bad-graph")
              repo(AshAge.TestRepo)
            end

            attributes do
              uuid_primary_key(:id)
            end
          end
        end

      assert error.path == [:age, :graph]
      assert :erl_anno.line(error.location) > 0
    end

    test "a valid graph name compiles cleanly" do
      refute_dsl_errors do
        defmodule Elixir.AshAge.DataLayer.TransformersTest.GoodGraph do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:tx_good_graph)
            repo(AshAge.TestRepo)
          end

          attributes do
            uuid_primary_key(:id)
          end
        end
      end
    end
  end

  describe "ValidateLabelFormat" do
    test "a label that is not a valid AGE identifier fails compilation" do
      error =
        assert_raise Spark.Error.DslError, ~r/Invalid label/, fn ->
          defmodule Elixir.AshAge.DataLayer.TransformersTest.BadLabel do
            use Ash.Resource,
              domain: AshAge.TestDomain,
              validate_domain_inclusion?: false,
              data_layer: AshAge.DataLayer

            age do
              graph(:tx_label_graph)
              repo(AshAge.TestRepo)
              label(:"1bad")
            end

            attributes do
              uuid_primary_key(:id)
            end
          end
        end

      assert error.path == [:age, :label]
      assert :erl_anno.line(error.location) > 0
    end
  end

  describe "EnsureLabelled" do
    test "label defaults to the resource module's short name when not configured" do
      refute_dsl_errors do
        defmodule Elixir.AshAge.DataLayer.TransformersTest.AutoLabelled do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:tx_auto_label)
            repo(AshAge.TestRepo)
          end

          attributes do
            uuid_primary_key(:id)
          end
        end
      end

      assert to_string(Info.label(Elixir.AshAge.DataLayer.TransformersTest.AutoLabelled)) ==
               "AutoLabelled"
    end

    test "an explicitly-configured label is kept as-is" do
      refute_dsl_errors do
        defmodule Elixir.AshAge.DataLayer.TransformersTest.CustomLabelled do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:tx_custom_label)
            repo(AshAge.TestRepo)
            label(:Custom)
          end

          attributes do
            uuid_primary_key(:id)
          end
        end
      end

      assert to_string(Info.label(Elixir.AshAge.DataLayer.TransformersTest.CustomLabelled)) ==
               "Custom"
    end
  end
end
