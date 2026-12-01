# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Errors.UpdateFailed do
  @moduledoc """
  Error for failed update operations.
  """

  alias AshAge.Errors.Redaction

  use Splode.Error, fields: [:resource, :reason], class: :invalid

  def message(%{resource: resource, reason: reason}) do
    "Update failed for #{inspect(resource)}: #{Redaction.safe_inspect(reason)}"
  end
end
