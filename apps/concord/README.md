# Concord

[![Build Status](https://github.com/gsmlg-dev/concord/workflows/CI/badge.svg)](https://github.com/gsmlg-dev/concord/actions)
[![Hex.pm](https://img.shields.io/hexpm/v/concord.svg)](https://hex.pm/packages/concord)
[![Documentation](https://img.shields.io/badge/docs-latest-blue.svg)](https://hexdocs.pm/concord/)
[![License](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)

> A distributed, strongly-consistent embedded key-value store built in Elixir using Viewstamped Replication.

**Concord** is an **embedded database** for Elixir applications — think SQLite for distributed coordination. Starts with your application, no separate infrastructure needed. Strong consistency guarantees with ETS-backed read performance.

## Key Features

- **Strong Consistency** — Viewstamped Replication ensures all nodes agree on data
- **High Performance** — ETS-backed reads with microsecond-level latency
- **Embedded Design** — Starts with your app, no external infrastructure
- **Linearizable Reads** — Eventual, leader, and strong names use the same quorum-confirmed VSR barrier
- **TTL Support** — Automatic key expiration with time-to-live
- **Bulk Operations** — Efficient batch processing (up to 500 items)
- **Value Compression** — Automatic compression for large values
- **Conditional Updates** — Compare-and-swap for optimistic concurrency
- **Secondary Indexes** — Query by indexed fields
- **Backup/Restore** — Compressed backups with integrity verification
- **Telemetry** — Built-in telemetry events for observability hooks

## Installation

```elixir
def deps do
  [{:concord, "~> 3.3.0"}]
end
```

## Quick Start

```elixir
# Store and retrieve data
Concord.put("user:1001", %{name: "Alice", role: "admin"})
{:ok, user} = Concord.get("user:1001")

# TTL (auto-expires after 1 hour)
Concord.put("session:abc", session_data, ttl: 3600)
{:ok, {data, remaining_ttl}} = Concord.get_with_ttl("session:abc")

# Bulk operations
Concord.put_many([{"k1", "v1"}, {"k2", "v2", 600}])
{:ok, results} = Concord.get_many(["k1", "k2"])

# Conditional update (compare-and-swap)
Concord.put_if("counter", 1, expected: 0)

# All accepted consistency names currently use a linearizable VSR query barrier
Concord.get("key", consistency: :eventual)
Concord.get("key", consistency: :leader)
Concord.get("key", consistency: :strong)
```

### Storage APIs

Concord's default API uses the VSR-backed cluster:

```elixir
Concord.put("cluster:key", "value")
Concord.Cluster.put("cluster:key", "value")
```

For data that must stay on only the current node, call the local API:

```elixir
Concord.Local.put("local:key", "value")
Concord.Local.KV.put("local:record", %{value: 1})
```

The local API uses the same Concord command/query semantics with separate
node-local ETS tables. It does not submit writes to VSR and does not replicate
data to cluster peers.

For durable node-local storage backed by Turso/libSQL, enable the Turso engine
and call `Concord.Turso`:

```elixir
Concord.Turso.put("turso:key", %{value: 1})
Concord.Turso.get("turso:key")
Concord.Turso.txn(%{
  compare: [{:exists, "turso:key", :==, true}],
  success: [{:put, "turso:key", %{value: 2}, %{}}],
  failure: []
})
```

`Concord.Turso` uses `ex_turso` and persists data to a local database file. It
does not submit writes to VSR and does not provide Concord cluster membership,
leases, watches, or secondary indexes. If `remote_url` (supporting `turso://`,
`libsql://`, or `https://` schemes) and `auth_token` are configured,
`Concord.Turso.sync/1` triggers Turso Cloud sync.

Use key-only pages to enumerate keys without loading stored values:

```elixir
Concord.Turso.list(prefix: "sessions/", limit: 100, keys_only: true, timeout: 5_000)
```

These pages preserve record metadata and use covering metadata indexes. Capture
`{:ok, r} = Concord.Turso.revision()` and pass `revision: r` to
each page and `Concord.KV.get(key, engine: :turso, revision: r)` to read the same
retained snapshot despite later appends, overwrites or deletions. Both lexical
orders and cursor continuation support that revision. Historical selection seeks
bounded batches of matching keys; key-only reads do not fetch stored values.
Historical lists return snapshot Records, including their actual metadata.
`Concord.KV.get/2` returns a historical value even with `metadata: true`: a
non-nil `:revision` takes precedence. Current point Records are available when
`:revision` is nil or omitted. For snapshot metadata and selected point values,
use key-only lists and point reads at the same revision; do not substitute
current metadata for historical list Records.
TTL visibility still uses the current wall clock. Future revisions are rejected;
database resets invalidate old snapshots, and history is not automatically pruned.
Older releases discarded prior versions on `touch`; those missing versions
cannot be recovered. Capture revisions after all writers are upgraded for
complete snapshots; older reads use the history that was actually retained.

Existing databases backfill current and historical metadata projections during
readiness, reading each existing record once; plan an upgrade window for large
stores. Original record/history bytes and revision counters remain unchanged.
The projections and key-seek indexes add storage and write work proportional to
keys, history and metadata. Before serving requests, `Concord.Turso.list(prefix: "", limit: 1,
keys_only: true, timeout: :infinity)` can complete the migration without a finite
deadline. By default, Turso list calls return `{:error, :timeout}` immediately
if the connection pool is busy. Use `queue: true` with a finite positive timeout
to wait for brief contention within the same admission, checkout, readiness and
query deadline. Queued lists share a finite capacity (default 64), configured by
`list_queue_capacity`; full capacity returns `{:error, :overloaded}`. Synchronous
native work cannot be forcibly interrupted.

Point, metadata and batch reads also preserve one finite timeout through
readiness, checkout and SQL. All batch keys share that budget; expiry returns
`{:error, :timeout}` and stops subsequent SQL. Public value and metadata getters
check the budget around decompression. Native work or decoding already in
progress can finish after expiry, so this is not a hard wall-clock cancellation
guarantee. Pass the caller's remaining timeout to each call when composing a
read and a later revision CAS; those calls remain separate operations.

Use `Concord.Turso.put_many_if/2` to append exact new keys and update related
metadata atomically, fenced by the metadata revision you observed:

```elixir
Concord.Turso.put_many_if([
  {"session/1/turn/002", %{text: "new turn"}},
  {"session/1/meta", %{title: "Updated"}}
], compare: [{:mod_revision, "session/1/meta", :==, observed_revision}])
```

Only supplied keys change; omitted earlier turns and session values retain their
records and history. The operation admits 500 total pairs, including metadata,
with 16 MiB logical/encoded values and a 64 MiB logical/encoded command including
keys and predicates, subject to lower configured caps. Predicates retain their
transaction limits; puts do not consume the generic 128-op/1 MB transaction
envelope. A successful nonempty batch shares one new revision and returns
`{:ok, %{succeeded: true, revision: revision, written: count}}`. A conflict returns
`succeeded: false`, the current revision and `written: 0` without mutation. Empty
batches compare without advancing the revision. Existing keys retain their
creation revision and increment their version, as with ordinary pair puts.

Validation, compression, acquisition, readiness and SQL share one `:timeout`
budget (default 5000 ms). Expiry before commit rolls back. An in-flight native
commit can finish late, and known successful acknowledgements are preserved.
There is no idempotency receipt; reconcile uncertain outcomes before retrying.
Use a fixed committed revision across multi-call historical readers.

Use `Concord.Turso.replace_prefix/3` to publish a complete transcript and related
metadata in one commit:

```elixir
Concord.Turso.replace_prefix("session/1/turn/", [
  {"session/1/turn/001", %{text: "replacement"}},
  {"session/1/meta", %{title: "Updated"}}
], compare: [{:mod_revision, "session/1/meta", :==, observed_revision}])
```

The operation removes stale prefix keys, overwrites retained keys, and writes
all supplied pairs at one revision. The 501-pair total bound admits 500 replacement
rows and one related metadata row. The `:max_batch_size` setting can lower that
bound; an explicit setting of 500 must be raised to 501 for the additional pair.
Generic batches stay capped at 500, while 16 MiB values, the 64 MiB command
envelope and generic transaction limits retain existing admission checks.
Comparisons fence the entire commit;
false predicates leave data and revision unchanged. Deletion work depends on
selected old keys. Timeout after native commit admission can have an uncertain
outcome; reconcile stored state before retrying. Use a fixed revision for
multi-call readers to observe a complete old or new publication.

Applications that only need the durable Turso KV engine can disable the Concord
VSR cluster runtime while still starting the Turso pool:

```elixir
config :concord,
  cluster_enabled: false,
  turso: [
    enabled: true,
    database: "./data/turso.db",
    pool_size: 1
  ]
```

For applications that need a regular Ecto SQL repository backed by
Turso/libSQL, use the optional Ecto adapter shipped by `ex_turso`:

```elixir
def deps do
  [
    {:concord, "~> 3.3.0"},
    {:ex_turso, "~> 3.3.0"},
    {:ecto_sql, "~> 3.14"}
  ]
end

defmodule MyApp.Repo do
  use Ecto.Repo,
    otp_app: :my_app,
    adapter: Ecto.Adapters.Turso
end

config :my_app, MyApp.Repo,
  database: "my_app.db",
  pool_size: 5
```

`Ecto.Adapters.Turso` is the supported equivalent when you need schema/query
semantics, migrations, constraints, indexes, transactions, and map/JSON fields.
Swap the adapter and connection options in the host application when using
PostgreSQL instead.

### Multi-Node Cluster

Every replica must use the same ordered membership list. Bootstrap is enabled
only for the first start of a new cluster; restart durable replicas with
`CONCORD_VSR_BOOTSTRAP=false`.

```bash
export CONCORD_VSR_MEMBERS=n1@127.0.0.1,n2@127.0.0.1,n3@127.0.0.1
export CONCORD_VSR_BOOTSTRAP=true

CONCORD_VSR_REPLICA_ID=n1@127.0.0.1 iex --name n1@127.0.0.1 --cookie concord -S mix
CONCORD_VSR_REPLICA_ID=n2@127.0.0.1 iex --name n2@127.0.0.1 --cookie concord -S mix
CONCORD_VSR_REPLICA_ID=n3@127.0.0.1 iex --name n3@127.0.0.1 --cookie concord -S mix
```

### Two-host synchronous mirror

For deployments that guarantee a single surviving writer on disconnection,
two distributed Erlang nodes can share one ordered stream of transactions.
Set the following on both hosts, using the other node's name for `:peer`.
The group, initial primary, command version and Erlang cookie must agree.
Each node needs its own durable metadata directory.

```elixir
config :concord, :mirror,
  group: "storage-pair",
  primary: :"store@host-a",
  peer: :"store@host-b",
  path: "/var/lib/concord/mirror",
  command_version: 1,
  assume_single_writer: true,
  bootstrap: true
```

Bootstrap both empty stores together. Set `:bootstrap` to `false` for
restarts. Ordinary Concord operations through either node are ordered
by the current owner. While synchronized, a successful command
is durable on both hosts. On loss of one host the eligible survivor can
commit to its own journal. The returning process checks journal identity
and history and synchronizes before it can take over. A restarted process
alone cannot establish whether its disk is current. After a total outage,
bring up both hosts together.

`Concord.Engine.Mirror.routing_status/1` reports the owner, the local
replica's eligibility, and the mirror state. Applications that reference
external files can provide the replication callbacks in
`Concord.Engine.Mirror` to include those files in the eligibility check.
During a network partition the deployment must ensure that only one side
accepts writes. Wrap background mutations in
`Concord.Engine.Mirror.with_paired_writes/1` to require durable
acknowledgements from both hosts. Apply the scope in each process performing
those mutations, including spawned tasks.

By default the journal retains the full command history. To bound it, back
up both roots, upgrade both peers, then set `checkpoint: true` with matching
retention options on both hosts. The default window is 1,024 revisions.
Historical reads at or below the compacted revision return
`{:error, {:compacted, floor}}`. Check each host with
`Concord.Engine.Mirror.checkpoint_status/0`.

Read the [checkpoint migration guide](https://github.com/gsmlg-dev/concord/blob/v3.3.0/docs/mirror-checkpoint.md)
before enabling this feature. Once either host persists a ready or active
anchor, you cannot disable checkpointing in place.

## Performance

Performance varies significantly depending on hardware, cluster size, and network topology. All accepted consistency names use the same VSR read path. Run `mix run benchmarks/run_benchmarks.exs` on your own hardware to get representative numbers.

## When to Use Concord

| Use Case | Fit |
|----------|-----|
| Feature Flags | Excellent |
| Session Storage | Excellent |
| Distributed Locks | Excellent |
| Config Management | Excellent |
| Rate Limiting | Good |
| API Response Cache | Great |
| Primary Database | Avoid (use PostgreSQL) |
| Large Blob Storage | Avoid (use S3) |

## Comparison

| Feature | Concord | etcd | Consul | ZooKeeper |
|---------|---------|------|--------|-----------|
| Language | Elixir | Go | Go | Java |
| Consistency | Strong (VSR) | Strong (Raft) | Strong (Raft) | Strong (Zab) |
| Storage | In-memory (ETS) | Disk (WAL) | Memory + Disk | Disk |
| Read Latency | 1-5ms | 5-20ms | 5-15ms | 5-20ms |
| Embedded | Yes | No | No | No |
| Multi-DC | No | Yes | Yes | Yes |


### Revision CAS for large values

```elixir
{:ok, %{succeeded: true, revision: revision, current_kv: %{value: nil}}} =
  Concord.compare_and_swap("history", history, mod_revision: 0)

{:ok, %{succeeded: succeeded, current_kv: current}} =
  Concord.compare_and_swap("history", updated_history, mod_revision: revision)
```

`compare_and_swap/3` atomically compares the visible modification revision
and stores one new value, up to the normal 16 MiB logical value limit. Node-local
`Concord.Turso.compare_and_swap/3` admits up to 32 MiB logical and encoded values
within the 64 MiB command limit; `config :concord, turso: [max_cas_value_bytes: n]`
can lower that cap. Replicated VSR commands keep the immutable 16 MiB limit. Revision
zero means absent, deleted or expired. Conflicts return current value-free
metadata without advancing the revision. The existing `KV.update_if/3`
transaction wrapper and generic transactions retain their 1,000,000-byte cap.
`Concord.Local` and `Concord.Turso` expose the same CAS API; Turso rejects leases.

VSR requires explicit `command_version: 2` on every writer after all replicas
have been upgraded. The default remains 0; writers 0/1 reject CAS with
`{:command_version_required, 2}`. Follow the reader-first rollout in
[configuration](../../docs/v1/configuration.md); v2 WAL/state has no downgrade
guarantee. One timeout budget covers validation through commit checks; an already
admitted engine write can finish after a caller timeout.
A timeout is not proof of no effect; reconcile the stored revision/history
before retrying. Known successful native commits retain their success ACK.

## Documentation

- **[Getting Started](../../docs/v1/getting-started.md)** — Installation, quick start, common use cases
- **[Elixir API Guide](../../docs/v1/elixir-guide.md)** — Read consistency aliases, CAS, queries, compression
- **[Backup & Restore](../../docs/v1/backup-restore.md)** — Data safety and disaster recovery
- **[Configuration](../../docs/v1/configuration.md)** — All configuration options
- **[Architecture](../../docs/v1/DESIGN.md)** — Design blueprint

## Contributing

1. Fork the repository
2. Create a feature branch
3. Add tests for new functionality
4. Ensure all tests pass (`mix test`)
5. Submit a pull request

## License

MIT License — See [LICENSE](LICENSE) for details.

## Acknowledgments

- The Viewstamped Replication and Viewstamped Replication Revisited papers
