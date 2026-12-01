# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.ValidateEdgeTest do
  use ExUnit.Case, async: true

  alias AshAge.Changes.{CreateEdge, DestroyEdge}
  alias AshAge.DataLayer.Info

  import Spark.Test, only: [assert_dsl_error: 2, dsl_errors: 1, refute_dsl_errors: 1]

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

          relationships do
            has_many(:rel, Destination, destination_attribute: :id)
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

  test "rejects an edge without a matching Ash relationship" do
    error =
      assert_dsl_error %Spark.Error.DslError{path: [:age, :edge, :rel]} do
        defmodule Elixir.AshAge.DataLayer.ValidateEdgeTest.MissingRelationship do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:ve_test)
            repo(AshAge.TestRepo)

            edge :rel do
              label(:REL)
              destination(__MODULE__)
            end
          end

          attributes do
            uuid_primary_key(:id)
          end
        end
      end

    assert error.message =~ "must name a declared Ash relationship"
    assert :erl_anno.line(error.location) > 0
  end

  test "rejects an edge and relationship with different destinations" do
    error =
      assert_dsl_error %Spark.Error.DslError{path: [:age, :edge, :rel]} do
        defmodule Elixir.AshAge.DataLayer.ValidateEdgeTest.MismatchedDestination do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:ve_destination)
            repo(AshAge.TestRepo)

            edge :rel do
              label(:REL)
              destination(Destination)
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

    assert error.message =~ "must match the destination"
  end

  test "rejects an edge to a destination with a composite primary key" do
    error =
      assert_dsl_error %Spark.Error.DslError{path: [:age, :edge, :rel]} do
        defmodule Elixir.AshAge.DataLayer.ValidateEdgeTest.CompositeDestination do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:ve_test)
            repo(AshAge.TestRepo)

            edge :rel do
              label(:REL)
              destination(__MODULE__)
            end
          end

          attributes do
            uuid_primary_key(:id)
            attribute(:part, :integer, primary_key?: true, allow_nil?: false)
          end

          relationships do
            has_many(:rel, __MODULE__, destination_attribute: :id)
          end
        end
      end

    assert error.message =~ "must have a single-attribute primary key"
  end

  test "edge changes require both named options and reject unknown keys" do
    for change <- [CreateEdge, DestroyEdge] do
      assert {:ok, opts} = change.init(edge: :rel, to: :target_id)
      assert opts[:edge] == :rel
      assert opts[:to] == :target_id

      assert {:error, message} = change.init(to: :target_id)
      assert message =~ "edge"
      assert {:error, message} = change.init(edge: :rel)
      assert message =~ "to"
      assert {:error, message} = change.init(edge: :rel, to: "target_id")
      assert message =~ "atom"
      assert {:error, message} = change.init(edge: :rel, to: :target_id, target: :other_id)
      assert message =~ "target"
    end
  end

  test "diagnoses missing options, undeclared edges and misspelled arguments on actions" do
    errors =
      dsl_errors do
        defmodule Elixir.AshAge.DataLayer.ValidateEdgeTest.InvalidChanges do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:ve_test)
            repo(AshAge.TestRepo)

            edge :rel do
              label(:REL)
              destination(__MODULE__)
            end
          end

          attributes do
            uuid_primary_key(:id)
          end

          relationships do
            has_many(:rel, __MODULE__, destination_attribute: :id)
          end

          actions do
            defaults([:read])

            create :missing_option do
              argument(:target_id, :uuid)
              change({CreateEdge, to: :target_id})
            end

            update :unknown_edge do
              require_atomic?(false)
              argument(:target_id, :uuid)
              change({CreateEdge, edge: :unknown, to: :target_id})
            end

            update :unknown_argument do
              require_atomic?(false)
              argument(:target_id, :uuid)
              change({DestroyEdge, edge: :rel, to: :targte_id})
            end
          end
        end
      end

    assert [{_, errors}] = errors
    errors = Map.new(errors, &{&1.path, &1})
    assert errors[[:actions, :create, :missing_option, :change]].message =~ "Missing required"
    assert errors[[:actions, :update, :unknown_edge, :change]].message =~ "no edge :unknown"

    argument_error = errors[[:actions, :update, :unknown_argument, :change]]
    assert argument_error.message =~ "to: :targte_id must name a declared action argument"
    assert :erl_anno.line(argument_error.location) > 0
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
