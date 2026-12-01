# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

# Used by `mix format`.
# Regenerate the exported DSL calls with `mix spark.formatter` after changing
# `AshAge.DataLayer`. Consumers can import the list with `import_deps: [:ash_age]`.
spark_locals_without_parens = [
  destination: 1,
  direction: 1,
  edge: 1,
  edge: 2,
  graph: 1,
  label: 1,
  properties: 1,
  repo: 1,
  rls_guc: 1,
  sensitive: 1,
  skip: 1,
  tenant_graph: 1
]

[
  import_deps: [:ash],
  inputs: ["{mix,.check,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  locals_without_parens: spark_locals_without_parens,
  export: [locals_without_parens: spark_locals_without_parens]
]
