# Turso

[![CI](https://github.com/gsmlg-dev/concord/actions/workflows/ci.yml/badge.svg)](https://github.com/gsmlg-dev/concord/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/ex_turso.svg)](https://hex.pm/packages/ex_turso)

An Elixir library that wraps the [`turso`](https://crates.io/crates/turso) Rust
crate (pinned to v0.9.0-pre.2) via [Rustler](https://github.com/rusterlium/rustler) NIFs, exposed
through a [`DBConnection`](https://hexdocs.pm/db_connection) pool.

It supports **local file databases** (and `":memory:"`), **Turso Cloud sync**
via embedded replicas, and turso's built-in **vector search** and **full-text
search** SQL features, with correct `ResourceArc` lifetime management and a
working connection pool. Ecto support is optional via `Ecto.Adapters.Turso`.

## Native binaries

ExTurso 3.1.18 builds the NIF from source. Rust 1.100.0 (`rustc` and `cargo`)
matching the BEAM architecture is the tested toolchain for this release.

The exact Turso 0.9.0-pre.2 prerelease includes the
[upstream FTS allocator fix](https://github.com/tursodatabase/turso/commit/28972ff38240f9c3b18beb567343796fe6dab3b0)
needed for Rust 1.100. Turso 0.8.3 and 0.8.4-pre.3 fail to build with FTS on
that compiler. Cloud sync and FTS remain enabled.

Future releases may provide precompiled binaries for:

| OS | Architectures |
| --- | --- |
| Linux | `aarch64`, `x86_64` |
| macOS | `aarch64`, `x86_64` |
| FreeBSD | `x86_64` |
| Windows | `x86_64` |

Releases also publish static NIF archives for static BEAM builds:

| Target | Archive |
| --- | --- |
| Linux amd64 musl | `ex_turso-vVERSION-static-x86_64-unknown-linux-musl.tar.gz` |
| Linux arm64 musl | `ex_turso-vVERSION-static-aarch64-unknown-linux-musl.tar.gz` |

Each archive contains `libex_turso.a`, which exports `ex_turso_nif_init` for
OTP's `ex_turso` static NIF library name. Use it when configuring OTP:

```sh
./configure --enable-static-nifs=/path/to/libex_turso.a:ex_turso
```

To build the archive from source instead:

```sh
TARGET=x86_64-unknown-linux-musl # or aarch64-unknown-linux-musl
rustup target add "$TARGET"
cargo build --manifest-path native/ex_turso/Cargo.toml \
  --target "$TARGET" \
  --release \
  --locked
nm -g --defined-only "native/ex_turso/target/$TARGET/release/libex_turso.a" \
  | grep ' ex_turso_nif_init$'
```

Use `cross build` instead of `cargo build` when building the arm64 musl archive
from a non-arm64 host.

## Installation

```elixir
def deps do
  [
    {:ex_turso, "~> 3.0"}
  ]
end
```

## Usage

Start a pool under your supervision tree:

```elixir
children = [
  {Turso, database: "my_app.db", name: MyApp.DB}
]

Supervisor.start_link(children, strategy: :one_for_one)
```

Then query and execute against the registered name:

```elixir
{:ok, _} = Turso.execute(MyApp.DB, "CREATE TABLE users (id INTEGER, name TEXT)")
{:ok, _} = Turso.execute(MyApp.DB, "INSERT INTO users VALUES (?, ?)", [1, "Alice"])

{:ok, %Turso.Result{rows: [%{"name" => "Alice"}]}} =
  Turso.query(MyApp.DB, "SELECT name FROM users WHERE id = ?", [1])
```

Transactions go through `DBConnection`:

```elixir
DBConnection.transaction(MyApp.DB, fn conn ->
  {:ok, _} = Turso.execute(conn, "UPDATE users SET name = ? WHERE id = ?", ["Bob", 1])
end)
```

Use `database: ":memory:"` for an in-memory database (one per pool connection).

Always pass values as bound parameters (`?`) rather than interpolating them
into the SQL string — statements are logged when a query errors.

Bound `Date`, `Time`, `NaiveDateTime` and UTC `DateTime` parameters use the
same text representation as Ecto schema fields, including in fragments and
upserts. ISO 8601 is the default. UTC datetimes keep the trailing `Z`.
Setting `config :ex_turso, :datetime_type, :text_datetime` formats both datetime
types as `YYYY-MM-DD HH:MM:SS` at second precision. Convert non-UTC datetimes
to UTC before binding them or the driver returns `:invalid_param`.

## Ecto

`Turso` includes an optional SQL adapter for Ecto. Add `ecto_sql` in the
application that uses Ecto:

```elixir
def deps do
  [
    {:ex_turso, "~> 3.0"},
    {:ecto_sql, "~> 3.14"}
  ]
end
```

Define your repo with `Ecto.Adapters.Turso`:

```elixir
defmodule MyApp.Repo do
  use Ecto.Repo,
    otp_app: :my_app,
    adapter: Ecto.Adapters.Turso
end
```

Configure it with the same database options used by `Turso`:

```elixir
config :my_app, MyApp.Repo,
  database: "my_app.db",
  pool_size: 5
```

The adapter supports regular `Ecto.Repo` schema/query operations and
`ecto_sql` migrations using Turso's SQLite-compatible SQL dialect. Streaming
and multi-result queries are not supported by the current native connection.

### Named inline CHECK constraints

Use `Ecto.Adapters.Turso.Migration.add_with_check/3` to declare a named CHECK
when creating a table or adding a column. It supports Ecto SQL 3.14 and 3.15.
Ecto SQL 3.15 validates the options passed to `Ecto.Migration.add/3` and raises
for the adapter's historical `:check` option.

```elixir
defmodule MyApp.Repo.Migrations.CreateUsers do
  use Ecto.Migration

  alias Ecto.Adapters.Turso.Migration

  def change do
    create table(:users) do
      Migration.add_with_check(:role, :string,
        null: false,
        check: [name: "users_role_check", expr: "role in ('admin', 'user')"]
      )
    end
  end
end
```

For an existing table, use the helper in an `alter` block with the original
column options and an appropriate default for existing rows.

```elixir
alter table(:users) do
  Migration.add_with_check(:role, :string,
    null: false,
    default: "user",
    check: [name: "users_role_check", expr: "role in ('admin', 'user')"]
  )
end
```

Both forms are reversible in `change/0`. Rolling back table creation drops
the table, and rolling back an added column drops that column and its inline
CHECK while preserving the other columns and rows. Invalid inserts and
updates raise a named CHECK violation, compatible with
`Ecto.Changeset.check_constraint/3`.

The `:check` value accepts a keyword list or map with `:name` and `:expr`.
Names may be atoms or strings and are quoted as SQL identifiers. Expressions
are non-empty SQL strings supplied by the migration author. The helper
requires a repo using `Ecto.Adapters.Turso`.

When upgrading historical create-table or add-column migrations, replace each
`add(column, type, check: ..., ...)` call with
`Migration.add_with_check(column, type, check: ..., ...)` and retain the same
constraint name, expression, and column options. Existing applied migrations
keep their stored schema. To change a CHECK on an existing column, use the
table-rebuild helper below. Turso rejects standalone
`create constraint(..., check: ...)` because its `ALTER TABLE ADD CONSTRAINT`
operation is unsupported.

### Large CHECK expressions

ExTurso 3.1.0 and later run native SQL execution on Rust blocking workers with
8 MiB stacks, so large, balanced CHECK expressions can run with the default
BEAM dirty IO scheduler stack settings. No larger `+sssdio` setting is required.

Update the application's locked dependencies to adopt this repair. Concord
applications must update `concord`, `ex_turso`, and `viewstamped_replication`
together because Concord requires its companion packages at the exact same
version.

Turso 0.8.3 still enforces a maximum expression tree depth of 100. Schema
authors must group long chains of predicates into balanced expressions to
stay within that limit. ExTurso does not rewrite application SQL or lift the
parser limit.

Existing tables retain their stored CHECK definitions. Apply constraint changes
through a reviewed migration or offline export/rebuild; editing an already
applied historical migration does not update an installed schema.

### Rebuilding a table for unsupported column changes

Turso does not safely support every `ALTER COLUMN` operation. For changes that
require replacing a table, use
`Ecto.Adapters.Turso.Migration.rebuild_table!/3` from explicit `up/0` and
`down/0` migrations. The helper requires the complete target table definition
and an explicit identifier-only copy mapping.

The `:create` callback receives an already quoted temporary table identifier:

```elixir
defmodule MyApp.Repo.Migrations.AllowNullableOwnerId do
  use Ecto.Migration

  @disable_ddl_transaction true

  def up do
    execute(fn -> rebuild(null: true) end)
  end

  def down do
    execute(fn -> rebuild(null: false) end)
  end

  defp rebuild(opts) do
    Ecto.Adapters.Turso.Migration.rebuild_table!(
      repo(),
      :github_import_runs,
      create: fn temporary_table -> create_sql(temporary_table, opts) end,
      copy: [:id, :source_owner_github_id, :source_repository_id],
      recreate: [:indexes, :triggers]
    )
  end

  defp create_sql(temporary_table, opts) do
    owner_nullability = if opts[:null], do: "", else: " NOT NULL"

    """
    CREATE TABLE #{temporary_table} (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_owner_github_id INTEGER#{owner_nullability},
      source_repository_id INTEGER,
      CONSTRAINT github_import_runs_owner_check
        CHECK (source_owner_github_id IS NOT NULL OR source_repository_id IS NOT NULL)
    )
    """
  end
end
```

The helper pins one connection, temporarily disables foreign-key enforcement,
creates and copies into the replacement table inside a transaction, restores
explicit indexes, triggers, and the AUTOINCREMENT sequence, runs foreign-key
and integrity checks, and restores the connection's original foreign-key
setting on every exit path. It rejects existing transactions, qualified table
names, generated or hidden columns, and copy mappings that do not preserve the
primary key. `:recreate` defaults to both indexes and triggers; an optional
`:validate` callback receives the checked-out transaction connection for
additional application checks. Built-in foreign-key and integrity checks
cannot be disabled. Application-specific backfills must be performed
separately.

## Full-text search

Turso enables Turso's embedded full-text search index support for local
databases. Use Turso's FTS index syntax:

```elixir
{:ok, _} = Turso.execute(MyApp.DB, "CREATE TABLE docs (id INTEGER PRIMARY KEY, content TEXT)")
{:ok, _} = Turso.execute(MyApp.DB, "CREATE INDEX docs_fts ON docs USING fts (content)")

{:ok, %Turso.Result{rows: rows}} =
  Turso.query(MyApp.DB, "SELECT id FROM docs WHERE (content) MATCH ?", ["search term"])
```

SQLite's FTS5 virtual table syntax, such as
`CREATE VIRTUAL TABLE docs_fts USING fts5(content)`, is not exposed by the
embedded `turso` crate v0.8.3 API. Use `CREATE INDEX ... USING fts` with `MATCH`
queries instead.

Turso 0.8.2 and later use a new FTS storage format. FTS indexes created by older
versions such as 0.7.2 must be rebuilt explicitly from their base tables;
they are not migrated automatically. Recreate each affected index with its
original columns and options:

```elixir
{:ok, _} = Turso.execute(MyApp.DB, "DROP INDEX docs_fts")
{:ok, _} = Turso.execute(MyApp.DB, "CREATE INDEX docs_fts ON docs USING fts (content)")
```

The base table's rows are preserved. Rebuilding enables MATCH queries and
writes that maintain the index with the new storage format.

## Turso Cloud sync

Pass `:remote_url` and `:auth_token` to open the local file as an embedded
replica of a Turso Cloud database (supports `turso://`, `libsql://`, and `https://` schemes):

```elixir
children = [
  {Turso,
   database: "replica.db",
   remote_url: "turso://my-db.turso.io",
   auth_token: fn -> System.fetch_env!("TURSO_AUTH_TOKEN") end,
   name: MyApp.DB}
]
```

`auth_token` accepts a string or a zero-arity function; prefer the function so
the token does not appear in supervisor child specs and crash reports.

Trigger a bidirectional sync (pull then push) with:

```elixir
:ok = Turso.sync(MyApp.DB)
```

Sync is rejected inside a transaction and on databases not configured with
`:remote_url`/`:auth_token`.

## Errors

Failures return `{:error, %Turso.Error{message: message, code: code}}`. The
`code` classifies the failure: `:busy` (locked, retryable), `:constraint`,
`:invalid_param` (unsupported bound parameter type), `:misuse`, `:error`, or
`:io`/`:corrupt` — the last two mark the connection as broken, so the pool
drops it and opens a fresh one.

## Architecture

| Layer | Module / file | Role |
| --- | --- | --- |
| Native | `native/ex_turso/src/lib.rs` | Rustler NIFs over `turso`, driven by a global Tokio runtime |
| NIF decls | `Turso.Native` | Loads the compiled NIF |
| Pooling | `Turso.Connection` | `DBConnection` behaviour implementation |
| Query | `Turso.Query` | Statement struct + `DBConnection.Query` protocol |
| Ecto | `Ecto.Adapters.Turso` | Optional `ecto_sql` adapter |
| Public API | `Turso` | `start_link/1`, `child_spec/1`, `query/3`, `execute/3` |
