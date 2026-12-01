# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.ValidateEdgeTest do
  use ExUnit.Case, async: true

  alias AshAge.DataLayer.Info

  import Spark.Test, only: [assert_dsl_error: 2, refute_dsl_errors: 1]

  defmodule Destination do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:ve_destination)
      repo(AshAge.TestRepo)
    end

    attributes do
      uuid_primary_key(:id)
    end
  end

  test "rejects an edge whose destination belongs to another graph" do
    error =
      assert_dsl_error %Spark.Error.DslError{} do
        defmodule Elixir.AshAge.DataLayer.ValidateEdgeTest.CrossGraph do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:ve_source)
            repo(AshAge.TestRepo)

            edge :rel do
              label(:REL)
              destination(Destination)
            end
          end

          attributes do
            uuid_primary_key(:id)
          end
        end
      end

    assert error.message =~ "edge endpoints must share one AGE repo and graph scope"
  end

  test "compile fails when an edge label is not a valid AGE identifier" do
    error =
      assert_dsl_error %Spark.Error.DslError{} do
        defmodule Elixir.AshAge.DataLayer.ValidateEdgeTest.BadEdgeLabel do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:ve_test)
            repo(AshAge.TestRepo)

            edge :rel do
              label(:"bad-label")
              destination(__MODULE__)
            end
          end

          attributes do
            uuid_primary_key(:id)
          end

          relationships do
            has_many(:rel, __MODULE__, destination_attribute: :id)
          end
        end
      end

    assert error.message =~ "invalid AGE identifier"
    # The verifier interpolates `inspect(bad)`, so the offending value appears
    # verbatim — pins the failure to THIS edge's label, not the other branch.
    assert error.message =~ "bad-label"
  end

  test "compile fails when an edge property key is not a valid AGE identifier" do
    error =
      assert_dsl_error %Spark.Error.DslError{} do
        defmodule Elixir.AshAge.DataLayer.ValidateEdgeTest.BadEdgeProperty do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:ve_prop_test)
            repo(AshAge.TestRepo)

            edge :rel do
              label(:RELATES)
              destination(__MODULE__)
              properties([:"bad-key"])
            end
          end

          attributes do
            uuid_primary_key(:id)
          end

          relationships do
            has_many(:rel, __MODULE__, destination_attribute: :id)
          end
        end
      end

    assert error.message =~ "invalid AGE identifier"
    # The verifier interpolates `inspect(bad)`, so the offending value appears
    # verbatim — pins the failure to THIS edge's property key, not the label.
    assert error.message =~ "bad-key"
  end

  test "compiles with a valid edge + properties" do
    refute_dsl_errors do
      defmodule Elixir.AshAge.DataLayer.ValidateEdgeTest.GoodEdge do
        use Ash.Resource,
          domain: AshAge.TestDomain,
          validate_domain_inclusion?: false,
          data_layer: AshAge.DataLayer

        age do
          graph(:ve_good)
          repo(AshAge.TestRepo)

          edge :rel do
            label(:RELATES)
            destination(__MODULE__)
            properties([:weight])
          end
        end

        attributes do
          uuid_primary_key(:id)
        end

        relationships do
          has_many(:rel, __MODULE__, destination_attribute: :id)
        end
      end
    end

    [edge] = Info.edges(AshAge.DataLayer.ValidateEdgeTest.GoodEdge)
    assert edge.label == :RELATES
    assert edge.properties == [:weight]
  end
end
