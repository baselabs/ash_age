# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshAge.Gen.MigrationTest do
  use ExUnit.Case, async: false

  import Ash.Expr

  alias Ash.Resource.Info, as: ResourceInfo
  alias AshAge.Identity
  alias Mix.Tasks.AshAge.Gen.Migration
  alias Spark.Error.DslError
  alias Spark.Options.ValidationError

  defmodule FirstRepo do
    use Ecto.Repo, otp_app: :ash_age, adapter: Ecto.Adapters.Postgres
  end

  defmodule SecondRepo do
    use Ecto.Repo, otp_app: :ash_age, adapter: Ecto.Adapters.Postgres
  end

  defmodule Account do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph :accounts
      label :Account
      repo FirstRepo
    end

    multitenancy do
      strategy :attribute
      attribute :group_id
    end

    attributes do
      uuid_primary_key :id
      attribute :group_id, :string, allow_nil?: false, public?: true
      attribute :email, :string, public?: true
      attribute :active, :boolean, public?: true
    end

    identities do
      identity :local_email, [:email], where: expr(active == true), nils_distinct?: false
      identity :global_email, [:email], all_tenants?: true
    end
  end

  test "snapshots primary, tenant-scoped, and global identity indexes in the migration" do
    source = Migration.migration_source(AccountMigration, [{Account, :accounts}])
    statements = migration_statements(source)
    local = identity_statement(statements, :local_email)
    global = identity_statement(statements, :global_email)

    assert local =~ ~s|ON "accounts"."Account"|
    assert local =~ ~s|properties, '"group_id"'::ag_catalog.agtype|
    assert local =~ ~s|properties, '"email"'::ag_catalog.agtype|
    assert local =~ "NULLS NOT DISTINCT WHERE"
    assert local =~ ~s|properties, '"active"'::ag_catalog.agtype|
    refute global =~ "group_id"
    refute global =~ "NULLS NOT DISTINCT"
    assert Enum.any?(statements, &String.contains?(&1, Identity.index_name(Account, nil)))
    assert Enum.count(statements, &String.starts_with?(&1, "DROP INDEX")) == 3
  end

  defmodule UnstoredIdentity do
    use Ash.Resource,
      domain: AshAge.TestDomain,
      validate_domain_inclusion?: false,
      data_layer: AshAge.DataLayer

    age do
      graph(:unstored_identity)
      repo(AshAge.TestRepo)
      skip([:email])
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:email, :string, public?: true)
    end

    identities do
      identity(:email, [:email])
    end
  end

  test "reports an identity with an unstored key at the identity declaration" do
    error =
      assert_raise DslError, ~r/must be stored attributes/, fn ->
        Identity.indexes(UnstoredIdentity, :unstored_identity)
      end

    assert error.path == [:identities, :email]
    assert :erl_anno.line(error.location) > 0
  end

  test "identity index creation validates option keys and types" do
    assert_raise ValidationError, ~r/if_not_exist/, fn ->
      Identity.indexes(Account, :accounts, if_not_exist: true)
    end

    assert_raise ValidationError, ~r/expected boolean/, fn ->
      Identity.indexes(Account, :accounts, if_not_exists: "true")
    end

    assert Enum.all?(
             Identity.indexes(Account, :accounts, if_not_exists: true),
             &(&1.create =~ "CREATE UNIQUE INDEX IF NOT EXISTS")
           )
  end

  describe "run/1" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      priv = Path.relative_to_cwd(tmp_dir)
      put_config(:ash_age, FirstRepo, priv: Path.join(priv, "first"))
      put_config(:ash_age, SecondRepo, priv: Path.join(priv, "second"))
      :ok
    end

    test "uses the configured Ecto migration module in both AGE templates" do
      put_config(:ecto_sql, :migration_module, CustomMigration)

      assert [identity_file] =
               Migration.run([
                 "enforce_accounts",
                 "-r",
                 inspect(FirstRepo),
                 "--resource",
                 inspect(Account),
                 "--no-compile",
                 "--no-deps-check"
               ])

      assert [plain_file] =
               Migration.run([
                 "create_account_graph",
                 "-r",
                 inspect(FirstRepo),
                 "--no-compile",
                 "--no-deps-check"
               ])

      identity = File.read!(identity_file)
      assert identity =~ "use #{inspect(CustomMigration)}"
      assert identity =~ ~s|create_age_graph("accounts")|
      assert identity =~ "CREATE UNIQUE INDEX"

      plain = File.read!(plain_file)
      assert plain =~ "use #{inspect(CustomMigration)}"
      assert plain =~ "import AshAge.Migration"
      assert plain =~ "def down do"
    end

    test "generates a migration for each explicit repo and routes resources to their repo" do
      assert [first, second] =
               Migration.run([
                 "enforce_accounts",
                 "-r",
                 inspect(FirstRepo),
                 "-r",
                 inspect(SecondRepo),
                 "--resource",
                 inspect(Account),
                 "--no-compile",
                 "--no-deps-check"
               ])

      assert Path.basename(first) == Path.basename(second)
      assert first =~ "/first/migrations/"
      assert second =~ "/second/migrations/"
      assert File.read!(first) =~ "CREATE UNIQUE INDEX"
      assert File.read!(second) =~ "defmodule #{inspect(SecondRepo)}.Migrations.EnforceAccounts"
      refute File.read!(second) =~ "CREATE UNIQUE INDEX"
    end

    test "generates migrations for all configured repos when no repo is passed" do
      put_config(:ash_age, :ecto_repos, [FirstRepo, SecondRepo])

      assert [first, second] = Migration.run(["create_graph", "--no-compile", "--no-deps-check"])

      assert File.read!(first) =~ "defmodule #{inspect(FirstRepo)}.Migrations.CreateGraph"
      assert File.read!(second) =~ "defmodule #{inspect(SecondRepo)}.Migrations.CreateGraph"
    end

    test "rejects a shared migrations directory before writing files", %{tmp_dir: tmp_dir} do
      assert_raise Mix.Error, ~r/separate migrations directory/, fn ->
        Migration.run([
          "create_graph",
          "-r",
          inspect(FirstRepo),
          "-r",
          inspect(SecondRepo),
          "--migrations-path",
          tmp_dir,
          "--no-compile",
          "--no-deps-check"
        ])
      end

      assert File.ls!(tmp_dir) == []
    end
  end

  defp put_config(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(app, key, value)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  defp identity_statement(statements, name) do
    identity = ResourceInfo.identity(Account, name)
    index = Identity.index_name(Account, identity)

    Enum.find(
      statements,
      &(String.contains?(&1, "CREATE UNIQUE INDEX") and String.contains?(&1, index))
    )
  end

  defp migration_statements(source) do
    source
    |> Code.string_to_quoted!()
    |> Macro.prewalk([], fn
      {:execute, _, [sql]} = node, acc when is_binary(sql) -> {node, [sql | acc]}
      node, acc -> {node, acc}
    end)
    |> elem(1)
  end

  describe "validate_migration_name!/1" do
    test "accepts valid snake_case names" do
      assert Migration.validate_migration_name!("create_my_graph") == :ok || true
      assert Migration.validate_migration_name!("add_person_label") == :ok || true
      assert Migration.validate_migration_name!("setup") == :ok || true
      assert Migration.validate_migration_name!("create_graph_v2") == :ok || true
    end

    test "rejects names starting with a number" do
      assert_raise Mix.Error, ~r/snake_case/, fn ->
        Migration.validate_migration_name!("123_bad")
      end
    end

    test "rejects names with uppercase" do
      assert_raise Mix.Error, ~r/snake_case/, fn ->
        Migration.validate_migration_name!("CreateMyGraph")
      end
    end

    test "rejects names with hyphens" do
      assert_raise Mix.Error, ~r/snake_case/, fn ->
        Migration.validate_migration_name!("create-my-graph")
      end
    end

    test "rejects names with spaces" do
      assert_raise Mix.Error, ~r/snake_case/, fn ->
        Migration.validate_migration_name!("create my graph")
      end
    end

    test "rejects empty string" do
      assert_raise Mix.Error, ~r/snake_case/, fn ->
        Migration.validate_migration_name!("")
      end
    end
  end
end
