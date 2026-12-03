<!--
SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
SPDX-License-Identifier: MIT
-->

# Contributing to AshAge

This guide covers development setup, checks, and the Hex release process for AshAge contributors.

## Prerequisites

- **Elixir** and **Erlang/OTP** as pinned in `.tool-versions` (the first version of each is the
  default). The package supports Elixir 1.17+ on Erlang/OTP 26+; CI proves that floor.
- **PostgreSQL** with the [Apache AGE](https://age.apache.org/) extension. CI tests
  PostgreSQL 16 with AGE 1.6.0.
- Run `CREATE EXTENSION IF NOT EXISTS age;` in your test database.

## Getting Started

```bash
git clone https://github.com/baselabs/ash_age.git
cd ash_age
mix deps.get
mix test
```

`mix test` runs the unit tests with no database. Set `AGE_DATABASE_URL` to a live AGE
database to run the integration tests as well:

```bash
docker compose up -d
AGE_DATABASE_URL=postgres://postgres:postgres@localhost:5462/ash_age_test mix test.integration
```

An empty `AGE_DATABASE_URL` still counts as set and starts the test Repo. For a run with
no database, unset it: `env -u AGE_DATABASE_URL mix test`.

## Checks

The pre-push check is `mix check` (`mix precommit` calls it). Run the full
check in GitHub CI. On the default toolchain, CI runs the static checks with
`mix check` and gives docs, the test suite against live AGE, and Dialyzer
dedicated jobs. The static checks cover compiler warnings, Elixir and DSL
formatting, strict Credo, Sobelow, Hex and Mix dependency audits, unused lock
entries, and REUSE licensing. GitHub's runner provides Python and pipx for the
pinned REUSE command.

To update formatting after changing the DSL:

```bash
mix spark.formatter
mix format
```

For DSL option documentation, edit the section and entity definitions in
`lib/data_layer.ex` and regenerate the checked-in reference with
`mix run scripts/gen_dsl_cheatsheet.exs`.

CI runs `mix hex.audit` and `mix deps.audit`. A new security advisory can turn CI
red with no code change. To find the fixed version,
query OSV (`curl -s https://api.osv.dev/v1/query -X POST -d
'{"package":{"name":"<dep>","ecosystem":"Hex"}}'`) and read each entry's
`affected[].ranges[].events[].fixed`, then bump the dependency, and any dependency whose
version constraint blocks it, to at least that version.

## Publication

Set the release version in `mix.exs` and stamp its section in `CHANGELOG.md` with all entries
for that version. Update `.github/hex-packages.json` when shipped files or Hex dependencies
change. The shared Hex action builds and verifies the package and docs in the CI `package`
job. The `qualified` check requires that job to pass, and CI retains the archives for seven days.

After the release commit lands, infra dispatches `publish.yml` from `master` with that full SHA
as `release_commit`. Use `qualification_run` to select the original CI run when reusing its
archives. The `upload` job verifies and uploads the qualified bytes in the `publish` environment
using Hex workload identity. The `read-back` job verifies the archives served by Hex and retains
them as `release-assets`.

After successful read-back, infra uses `bin/release-tag` to annotate
`baselabs_ash_age-v<version>` on the verified commit and record the GitHub release.

## Reporting Issues

Use the [issue templates](https://github.com/baselabs/ash_age/issues/new/choose) on GitHub. Include your Elixir, OTP, and Apache AGE versions.

## License

By contributing, you agree that your contributions will be licensed under the MIT License.
