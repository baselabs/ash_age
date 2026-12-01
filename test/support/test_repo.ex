# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.TestRepo do
  @moduledoc false
  use Ecto.Repo, otp_app: :ash_age, adapter: Ecto.Adapters.Postgres
end
