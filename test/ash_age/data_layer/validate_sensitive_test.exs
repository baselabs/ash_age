# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.ValidateSensitiveTest do
  use ExUnit.Case, async: true

  alias AshAge.DataLayer.Info

  import Spark.Test, only: [assert_dsl_error: 2, refute_dsl_errors: 1]

  # POSITIVE CONTROL: a conforming classification compiles (binary attr,
  # skipped attr, binary-typed edge-property argument). refute_dsl_errors is
  # load-bearing: Spark surfaces verifier errors as compiler WARNINGS, so a
  # bare defmodule would still compile if the verifier over-fired.
  test "a conforming sensitive declaration compiles" do
    refute_dsl_errors do
      defmodule Elixir.AshAge.DataLayer.ValidateSensitiveTest.Good do
        use Ash.Resource,
          domain: AshAge.TestDomain,
          validate_domain_inclusion?: false,
          data_layer: AshAge.DataLayer

        age do
          graph(:vs_good)
          repo(AshAge.TestRepo)
          skip([:derived])
          sensitive([:ssn, :derived])
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:ssn, :binary, public?: true)
          attribute(:derived, :string, public?: true)
        end

        actions do
          defaults([:read])
        end
      end
    end

    assert Info.sensitive(AshAge.DataLayer.ValidateSensitiveTest.Good) == [:ssn, :derived]
  end

  test "rejects an unknown sensitive attribute name" do
    error =
      assert_dsl_error %Spark.Error.DslError{} do
        defmodule Elixir.AshAge.DataLayer.ValidateSensitiveTest.Typo do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:vs_typo)
            repo(AshAge.TestRepo)
            sensitive([:ssnn])
          end

          attributes do
            uuid_primary_key(:id)
            attribute(:ssn, :binary, public?: true)
          end
        end
      end

    assert error.message =~ "ssnn"
    assert error.message =~ "not a declared attribute"
    assert :erl_anno.line(error.location) > 0
  end

  test "rejects a stored plaintext attribute declared sensitive" do
    error =
      assert_dsl_error %Spark.Error.DslError{} do
        defmodule Elixir.AshAge.DataLayer.ValidateSensitiveTest.Plain do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:vs_plain)
            repo(AshAge.TestRepo)
            sensitive([:ssn])
          end

          attributes do
            uuid_primary_key(:id)
            attribute(:ssn, :string, public?: true)
          end
        end
      end

    assert error.message =~ "ssn"
    assert error.message =~ "binary-storage-typed or listed in `skip`"
  end

  test "rejects a sensitive attribute stored as an array of binaries" do
    # binary_storage?({:array, :binary}) is deliberately false (elements are
    # never tagged; JSON cannot hold raw bytes in lists) and must reject a sensitive array-of-binary rather than let it store untagged.
    error =
      assert_dsl_error %Spark.Error.DslError{} do
        defmodule Elixir.AshAge.DataLayer.ValidateSensitiveTest.ArrayBin do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:vs_array_bin)
            repo(AshAge.TestRepo)
            sensitive([:hashes])
          end

          attributes do
            uuid_primary_key(:id)
            attribute(:hashes, {:array, :binary}, public?: true)
          end
        end
      end

    assert error.message =~ "hashes"
    assert error.message =~ "binary-storage-typed or listed in `skip`"
  end

  test "rejects a sensitive multitenancy discriminator" do
    # A string discriminator isolates the sensitivity error from the binary-type rule.
    error =
      assert_dsl_error %Spark.Error.DslError{path: [:age, :sensitive]} do
        defmodule Elixir.AshAge.DataLayer.ValidateSensitiveTest.TenantSens do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:vs_tenant)
            repo(AshAge.TestRepo)
            sensitive([:tenant_id])
          end

          multitenancy do
            strategy(:attribute)
            attribute(:tenant_id)
          end

          attributes do
            uuid_primary_key(:id)
            attribute(:tenant_id, :string, public?: true)
          end
        end
      end

    assert error.message =~ "tenant_id"
    assert error.message =~ "plaintext selector by design"
  end

  test "an edge property named after a sensitive attribute requires binary-typed arguments" do
    error =
      assert_dsl_error %Spark.Error.DslError{} do
        defmodule Elixir.AshAge.DataLayer.ValidateSensitiveTest.EdgeLeak do
          use Ash.Resource,
            domain: AshAge.TestDomain,
            validate_domain_inclusion?: false,
            data_layer: AshAge.DataLayer

          age do
            graph(:vs_edge)
            repo(AshAge.TestRepo)
            sensitive([:ssn])

            edge :rel do
              label(:REL)
              destination(__MODULE__)
              properties([:ssn])
            end
          end

          attributes do
            uuid_primary_key(:id)
            attribute(:ssn, :binary, public?: true)
          end

          relationships do
            has_many(:rel, __MODULE__, destination_attribute: :id)
          end

          actions do
            defaults([:read])

            create :create do
              argument(:ssn, :string)
            end
          end
        end
      end

    assert error.message =~ "ssn"
    assert error.message =~ "binary-storage-typed declared action argument"
    # names the offending action so a multi-action resource is debuggable
    assert error.message =~ "action :create"
    assert error.path == [:actions, :create, :create, :argument, :ssn]
    assert :erl_anno.line(error.location) > 0
  end

  test "accepts a sensitive edge property with a binary-typed argument" do
    refute_dsl_errors do
      defmodule Elixir.AshAge.DataLayer.ValidateSensitiveTest.EdgeOk do
        use Ash.Resource,
          domain: AshAge.TestDomain,
          validate_domain_inclusion?: false,
          data_layer: AshAge.DataLayer

        age do
          graph(:vs_edge_ok)
          repo(AshAge.TestRepo)
          sensitive([:ssn])

          edge :rel do
            label(:REL)
            destination(__MODULE__)
            properties([:ssn])
          end
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:ssn, :binary, public?: true)
        end

        relationships do
          has_many(:rel, __MODULE__, destination_attribute: :id)
        end

        actions do
          defaults([:read])

          create :create do
            argument(:ssn, :binary)
          end
        end
      end
    end

    assert Info.sensitive(AshAge.DataLayer.ValidateSensitiveTest.EdgeOk) == [:ssn]
  end

  # Actions may omit the argument. The change still checks its declared type
  # if a value is injected at runtime.
  test "accepts a sensitive edge property with no same-named argument" do
    refute_dsl_errors do
      defmodule Elixir.AshAge.DataLayer.ValidateSensitiveTest.EdgeNoArgs do
        use Ash.Resource,
          domain: AshAge.TestDomain,
          validate_domain_inclusion?: false,
          data_layer: AshAge.DataLayer

        age do
          graph(:vs_edge_noargs)
          repo(AshAge.TestRepo)
          sensitive([:ssn])

          edge :rel do
            label(:REL)
            destination(__MODULE__)
            properties([:ssn])
          end
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:ssn, :binary, public?: true)
        end

        relationships do
          has_many(:rel, __MODULE__, destination_attribute: :id)
        end

        actions do
          defaults([:read])
        end
      end
    end

    assert Info.sensitive(AshAge.DataLayer.ValidateSensitiveTest.EdgeNoArgs) == [:ssn]
  end
end
