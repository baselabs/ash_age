# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.RlsRoleHelper do
  @moduledoc """
  Integration tests use a temporary non-superuser role without BYPASSRLS to
  exercise PostgreSQL row-level security. SET LOCAL ROLE limits the role to the
  test transaction. Role and schema names are validated before use in SQL.
  """
  alias AshAge.DataCase
  alias AshAge.Migration

  @role_options [access: [type: {:in, [:read_write, :read_only]}, default: :read_write]]

  @doc """
  Drops (via `reset_role/1`) then creates a throwaway `NOLOGIN` non-superuser role
  and grants it the privileges an application connection needs on `ag_catalog` and
  the test graph's schema. Idempotent. Pair with `reset_role/1` in an `after`.

  `:access` selects the table-privilege level:

    * `:read_write` (default) — `SELECT, INSERT, UPDATE, DELETE` plus sequence
      `USAGE, SELECT`;
    * `:read_only` — `SELECT` only, without sequence grants.
  """
  def create_role(role, graph, opts \\ []) do
    role = Migration.validate_identifier!(role)
    graph = Migration.validate_identifier!(graph)
    access = Spark.Options.validate!(opts, @role_options)[:access]
    table_privs = table_privileges(access)

    reset_role(role)
    DataCase.exec(~s|CREATE ROLE #{role} NOLOGIN|)
    DataCase.exec(~s|GRANT USAGE ON SCHEMA ag_catalog, #{graph} TO #{role}|)
    DataCase.exec(~s|GRANT #{table_privs} ON ALL TABLES IN SCHEMA ag_catalog TO #{role}|)
    DataCase.exec(~s|GRANT #{table_privs} ON ALL TABLES IN SCHEMA #{graph} TO #{role}|)

    if access == :read_write do
      DataCase.exec(~s|GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA #{graph} TO #{role}|)
    end

    :ok
  end

  # Fixed privilege lists keyed by the `:access` atom. The atom selects a hardcoded
  # string; it is never itself interpolated, so no untrusted value reaches the GRANT.
  defp table_privileges(:read_write), do: "SELECT, INSERT, UPDATE, DELETE"
  defp table_privileges(:read_only), do: "SELECT"

  @doc """
  Idempotently drops the test role and everything it owns.
  """
  def reset_role(role) do
    role = Migration.validate_identifier!(role)

    DataCase.exec(
      ~s|DO $$ BEGIN IF EXISTS (SELECT FROM pg_roles WHERE rolname = '#{role}') THEN EXECUTE 'DROP OWNED BY #{role}'; EXECUTE 'DROP ROLE #{role}'; END IF; END $$|
    )
  end

  @doc """
  Runs `fun` inside a `TestRepo.transaction` after `SET LOCAL ROLE <role>`, so the
  body executes as the non-superuser role on one pinned connection (the topology
  under which RLS applies). Returns the raw `TestRepo.transaction/1` result
  (`{:ok, value}` / `{:error, reason}`) so callers can match on the shape they need.
  """
  def in_role_txn(role, fun) when is_function(fun, 0) do
    role = Migration.validate_identifier!(role)

    AshAge.TestRepo.transaction(fn ->
      DataCase.exec(~s|SET LOCAL ROLE #{role}|)
      fun.()
    end)
  end
end
