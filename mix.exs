# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.MixProject do
  use Mix.Project

  @version "3.0.0"
  @source_url "https://github.com/baselabs/ash_age"

  def project do
    [
      app: :ash_age,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      # Spark records DSL source locations only with debug info, which mix test
      # turns off for test files by default.
      test_elixirc_options: [debug_info: true],
      consolidate_protocols: Mix.env() != :test,
      deps: deps(),
      package: package(),
      docs: docs(),
      aliases: aliases(),
      name: "AshAge",
      description: "Ash Framework DataLayer for Apache AGE graph database",
      source_url: @source_url,
      homepage_url: @source_url,
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit],
        plt_core_path: "priv/plts",
        plt_local_path: "priv/plts"
      ]
    ]
  end

  def cli do
    [
      preferred_envs: [
        "test.watch": :test,
        "test.unit": :test,
        "test.integration": :test,
        check: :test,
        precommit: :test,
        credo: :test,
        dialyzer: :test
      ]
    ]
  end

  def application do
    [
      extra_applications: [:crypto, :logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # Runtime dependencies
      {:ash, ">= 3.39.0 and < 4.0.0-0"},
      {:splode, "~> 0.3"},
      {:spark, ">= 2.3.3 and < 3.0.0-0"},
      {:jason, "~> 1.2"},
      {:ecto, ">= 3.14.3 and < 4.0.0-0"},
      {:ecto_sql, "~> 3.10"},
      {:postgrex, ">= 0.22.4 and < 2.0.0-0"},
      {:db_connection, ">= 2.10.3 and < 3.0.0-0"},
      {:telemetry, "~> 1.0"},
      {:decimal, ">= 3.1.2 and < 4.0.0-0"},
      # Constrain Reactor's transitive dependency to versions without the published advisory.
      {:ymlr, ">= 5.1.6 and < 6.0.0-0", optional: true},

      # Dev/Test dependencies
      # Igniter powers `mix ash_age.install` / `mix igniter.install ash_age`
      # (code-generating installer). The dep is build-only: consumers never
      # pull it unless they install igniter themselves; the installer module
      # is guarded by Code.ensure_loaded?(Igniter).
      {:igniter, ">= 0.6.29 and < 1.0.0-0", only: [:dev, :test], runtime: false},
      {:ex_check, "~> 0.17.1", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.31", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.19.0", only: [:dev, :test], runtime: false},
      # Pure-Elixir SAT solver so Ash.Policy filter-producing policies can be
      # verified + exercised in the test suite (the policy-authorized atomic
      # update path). Host apps that use policies bring their own solver.
      {:simple_sat, "~> 0.1", only: [:dev, :test], runtime: false},
      # Test-only: proves the documented race-free-upsert pattern with
      # ash_onetime (the owner's keyed-admission library) — see
      # documentation/idempotent-upserts.md. Not a runtime dependency.
      {:ash_onetime, "~> 1.6", only: :test, runtime: false}
    ]
  end

  defp package do
    [
      maintainers: ["rjpalermo"],
      files: ~w(lib .formatter.exs mix.exs README* LICENSE* CHANGELOG* usage-rules.md),
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/master/CHANGELOG.md"
      }
    ]
  end

  defp docs do
    [
      main: "readme",
      # EPUB embeds build time; HTML and Markdown are reproducible.
      formatters: ["html", "markdown"],
      source_ref: "baselabs_ash_age-v#{@version}",
      source_url: @source_url,
      # The changelog references internal and historical functions by name;
      # those are expected not to resolve as hexdocs links.
      skip_undefined_reference_warnings_on: ["CHANGELOG.md"],
      extras: [
        "README.md",
        "notebooks/getting_started.livemd",
        "usage-rules.md",
        "documentation/troubleshooting.md",
        "documentation/testing.md",
        "documentation/idempotent-upserts.md",
        "documentation/webhooks-with-ash-hooks.md",
        "documentation/dsls/DSL-AshAge.DataLayer.md",
        "CHANGELOG.md",
        "CONTRIBUTING.md",
        "LICENSE"
      ],
      groups_for_extras: [
        Guides: [
          "notebooks/getting_started.livemd",
          "documentation/troubleshooting.md",
          "documentation/testing.md",
          "documentation/idempotent-upserts.md",
          "documentation/webhooks-with-ash-hooks.md"
        ],
        Reference: ["documentation/dsls/DSL-AshAge.DataLayer.md", "usage-rules.md"]
      ],
      groups_for_modules: [
        "Data Layer": [AshAge, AshAge.DataLayer, AshAge.DataLayer.Info, AshAge.Edge],
        Types: [
          AshAge.Type.Agtype,
          AshAge.Type.Vertex,
          AshAge.Type.Edge,
          AshAge.Type.Path,
          AshAge.Type.Cast,
          AshAge.Postgrex.AgtypeExtension
        ],
        Cypher: [AshAge.Cypher.Parameterized],
        Query: [AshAge.Query, AshAge.Query.Filter],
        Relationships: [
          AshAge.ManualRelationships.Traverse,
          AshAge.Changes.CreateEdge,
          AshAge.Changes.DestroyEdge
        ],
        "Multitenancy & RLS": [AshAge.Multitenancy],
        Verifiers: [
          AshAge.DataLayer.Verifiers.ValidateSensitive,
          AshAge.DataLayer.Verifiers.ValidateSkip,
          AshAge.DataLayer.Verifiers.ValidateMultitenancyAttr,
          AshAge.DataLayer.Verifiers.ValidateEdge
        ],
        Errors: [
          AshAge.Errors.CreateFailed,
          AshAge.Errors.QueryFailed,
          AshAge.Errors.UpdateFailed,
          AshAge.Errors.UnsupportedFilter
        ],
        Utilities: [AshAge.Graph, AshAge.Session, AshAge.Migration],
        "Mix Tasks": [
          Mix.Tasks.AshAge.Install,
          Mix.Tasks.AshAge.Gen.Migration,
          Mix.Tasks.AshAge.Verify
        ]
      ]
    ]
  end

  defp aliases do
    [
      quality: ["format --check-formatted", "credo --strict", "dialyzer"],
      precommit: "check",
      sobelow: "sobelow --skip",
      "spark.formatter": "spark.formatter --extensions AshAge.DataLayer",
      # test_helper.exs starts the Repo whenever AGE_DATABASE_URL is set, even
      # to an empty string; unset it for a run with no database.
      "test.unit": ["test --exclude integration"],
      "test.integration": ["test --only integration"]
    ]
  end
end
