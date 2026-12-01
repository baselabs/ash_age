# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.DataLayer.Verifiers.ValidateRepo do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias AshAge.DataLayer.Info
  alias Spark.Dsl.Extension
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl) do
    repo = Info.repo(dsl)

    if Spark.implements_behaviour?(repo, Ecto.Repo) do
      :ok
    else
      {:error,
       DslError.exception(
         module: Verifier.get_persisted(dsl, :module),
         path: [:age, :repo],
         location: Extension.get_opt_anno(dsl, [:age], :repo),
         message: "expected an Ecto.Repo module, got #{inspect(repo)}"
       )}
    end
  end
end
