# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

# Spark records DSL source annotations only when debug_info is on, and .exs
# files compile without it. Enable it before the test files load so resources
# defined in tests carry the locations their diagnostics assert.
Code.put_compiler_option(:debug_info, true)

# Start the test Repo only when a live AGE database is configured via
# AGE_DATABASE_URL; otherwise exclude :integration-tagged tests so the pure-unit
# suite runs anywhere with no database. CI sets AGE_DATABASE_URL on the test job.
if System.get_env("AGE_DATABASE_URL") do
  {:ok, _} = AshAge.TestRepo.start_link()
  Ecto.Adapters.SQL.Sandbox.mode(AshAge.TestRepo, :manual)
  ExUnit.start()
else
  ExUnit.start(exclude: [:integration])
end
