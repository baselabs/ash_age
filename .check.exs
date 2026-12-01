# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

reuse_spec = "reuse[charset-normalizer]==6.3.0"

[
  retry: false,
  tools: [
    {:formatter,
     command: "mix do spark.formatter --check + format --check-formatted",
     fix: "mix do spark.formatter + format"},
    {:credo, "mix credo --strict"},
    {:sobelow, "mix sobelow --exit low"},
    {:hex_audit, "mix hex.audit"},
    {:ex_doc, "mix docs --warnings-as-errors", env: %{"MIX_ENV" => "dev"}},
    {:reuse, command: ["pipx", "run", "--spec", reuse_spec, "reuse", "lint", "-q"]}
  ]
]
