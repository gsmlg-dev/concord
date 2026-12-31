# Mirror checkpoints and bounded revision history

This feature is opt-in for the two-host Mirror engine. It requires a matching build of Concord and the umbrella's viewstamped_replication storage library. The VSR protocol and its ordinary checkpoint interface stay separate. For the motivating workload see [Concord #129](https://github.com/gsmlg-dev/concord/issues/129) and [ESS #37](https://github.com/gsmlg-opt/ex_storage_service/issues/37#issuecomment-7779773512).

## Before enabling

1. Use two isolated test replicas with their own dedicated writable journal directories. Keep the group, primary, ordered pair of node names and command version unchanged. Set bootstrap only for new empty storage. Enforce a single authorized writer outside Mirror, including any background writers. Two peers alone cannot fence a partition.
2. Preserve a consistent offline backup of both original roots and related artifacts before migration. Never copy a live WAL in isolation. Validate the full logical state, revision, receipts, CAS tokens, TTL, leases, indexes and artifact availability on disposable copies. A filesystem must support durable file sync, atomic rename within a directory and directory sync.
3. Upgrade both binaries with checkpoint disabled first. Version 1 and 2 WAL frames can coexist. New appends use write version 2 even before negotiation. The command envelope stays at its original version. Reject ambiguous v1 tails and complete corrupt frames. A demonstrably incomplete v2 tail can be trimmed at the last validated boundary, outside the sealed prefix.
4. Set `checkpoint: true` in both existing Mirror configurations with the same retention policy. When both sessions advertise protocol 1 and have the same verified committed cursor with no pending op, each syncs a ready anchor before activation. The handshake is resumable. A mixed pair without a stored anchor remains on its original full journal. New maintenance entries and physical cuts require activation.
5. Wait for both nodes to become eligible. Check `Concord.Engine.Mirror.checkpoint_status/0` locally on each node. `Concord.Engine.Mirror.checkpoint/0` schedules a local asynchronous cut. Wait for a generation increase, check the base, last error and pending work. If a cut was already running its base may predate the request. A second successful cut retires the large legacy predecessor. Do not delete files by hand.
6. Once ready or active has been persisted, disabling the feature is rejected on restart. Do not run old binaries against these directories. A rollback requires a coordinated restore from a consistent pre-migration backup and reconciliation of later writes. A prior generation alone cannot reconstruct subsequent acknowledgements. No automatic reseeding or downgrade is provided.

## Options and signals

The following defaults apply to Concord 3.4.1. Calibrate them with a representative workload before enabling checkpointing.

| Mirror option | Default | Behavior |
| --- | ---: | --- |
| checkpoint | false | Enables the local capability and retention indexes |
| checkpoint_ops | 4096 | Committed operations since the base, including maintenance |
| checkpoint_bytes | 16 MiB | Active WAL trigger in bytes |
| checkpoint_interval_ms | 900000 for `:disk`, 60000 otherwise | Attempt a dirty checkpoint, skip an idle clean head |
| checkpoint_max_bytes | 512 MiB | Limit per logical snapshot file, also checked on incoming transfer |
| wal_hard_bytes | 32 MiB | Bound the active generation WAL, preflight append plus completion and 8192 bytes of protocol headroom |
| journal_max_bytes | 32 MiB | Sum of encoded retained entries including a pending prepare |
| retain_revisions | 1024 | Readable window behind the current revision, at least one |
| retention_batch_size | 256 | Per maintenance op, 1 through 4096 rows |
| history_max_bytes | 32 MiB | Reject growth past the history map budget |
| requests_max_bytes | :infinity | Optional byte admission limit, existing receipt count and revision rules still apply |

Disk catalogs can rewrite hundreds of MiB after just a few maintenance operations. The longer periodic interval coalesces these updates. An explicit interval overrides either default. Check `checkpoint.interval_ms` locally. Operation and byte thresholds still trigger on writes, and manual requests remain available. WAL sync and admission limits are unchanged.

Byte options use integer bytes. The WAL trigger plus the reserve must be less than the hard limit. Mirror reports the local storage counters under `checkpoint` together with the actual frame writer version. Journal, history and request sizes use external term size estimates. The counts exclude ETS copies, binary sharing, BEAM heap overhead, current values, change log events and in-flight work. They do not measure RSS. At rest after the second published cut, budget for two WALs, two snapshots, two manifests and CURRENT. During staging add one generation or a transfer file and temporary root. During legacy import allow the full unbounded old WAL, decoded log and initial working state. Measure actual cgroup peak. A valid large legacy root may exceed the target memory or disk limits before it can be compacted.

The event `[:concord, :mirror, :checkpoint]` carries native duration, generation, WAL and checkpoint bytes and base op, with outcome in metadata. It contains no keys or values. Check `last_error`, `in_progress`, `active`, the base-to-commit gap, physical directory usage and the peer's eligibility. Capacity errors include `:wal_capacity`, `:mirror_journal_limit`, `:mirror_history_limit`, `:mirror_requests_limit` and `:checkpoint_capacity`. A blocked workload needs capacity or policy review. Retention does not evict a still-valid receipt to admit a new one. Lowering a budget below the required working set can stall progress. A storage error with uncertain durability stops the writer for recovery. Staging-only errors retain the published root and retry with a delay.

The `[:concord, :mirror, :routing_status]` event measures request duration, queue wait, local replica lookup and peer lookup including prefix verification (`duration`, `queue_duration`, `local_duration`, `peer_duration` in native time units). Outcome metadata reports the routing state, `:timeout` or `:error`. An expired queued probe reports when dequeued. No cached route grants permission to write.

## Live catalog memory

Mirror accepts `materialized_views: :full` (default) or `:compact` in its local configuration, independently of checkpoint negotiation. Compact mode skips the legacy `:concord_store` and `:concord_current` ETS copies at startup, on commit, during maintenance and after peer installation. Use public Concord reads, including revision and paginated queries. Keep `:full` if local integrations read those ETS tables directly. The history, lease, index and Sync views remain available.

On cold recovery and peer installation, compact mode can reuse an already decoded current value in the corresponding store row. The decoder checks exact term equality first. A mismatch stays intact for normal validation. CRC, digest, duplicate-key, safe peer decoding and revision checks are unchanged. This requires the matching VSR package.

Changing the setting requires restarting the replica. It is local to the process and can differ between peers. It does not change journal identity, command versions, Core records, checkpoint format or the single-writer contract. Switching back to `:full` rebuilds both views and requires space for them. The setting does not allow disabling a persisted checkpoint capability.

### Local catalog backend

| `catalog_backend` | Live data | Requirements |
| --- | --- | --- |
| `:maps` (default) | Store and current maps plus an ordered key index | Either view mode |
| `:ordered` | One immutable ordered key tree containing live records | `checkpoint: true`, compact views |
| `:disk` | One immutable ordered key tree containing local file offsets, lengths and CRCs | Same as ordered, with writable scratch space beside the journal directory |

Both new modes select compact views when omitted. An explicit `:full` conflicts with these modes. Use the matching VSR package for the streaming table API. Configure this independently per replica and restart to switch. No offline rewrite, membership change or new protocol flag is needed. Old map readers can consume the resulting stream. The order of rows and therefore its byte digest may change. Each transfer verifies the digest of the actual offered bytes.

A current record defines the common store projection. Older raw backup values, tuples and other exact encodings are retained as sparse exceptions until replacement or deletion. Snapshot recovery rejects duplicate keys, missing projections, value or expiry mismatches, invalid revisions and inconsistent leases. New streams check corresponding keys in order. Older unsorted streams need an additional temporary key set for the unordered suffix. The writer validates records in its existing bounded steps before publication. Index reconstruction, exceptional rows, leases, large individual records and the final installation can still occupy the replica for longer.

The disk backend uses an exclusive temporary file unlinked before the first row is written. It requires Unix open-file unlink semantics. Place the journal and its parent directory on a real local filesystem with free capacity. A memory-backed filesystem consumes the memory budget. The per-replica file is disposable and never reopened. There is no application row cache. The kernel can retain file pages and charge them to the cgroup. Each read checks length, CRC, decoded size and key. Only committed changes reach the file. Failure after a WAL commit requires replica recovery and a client may observe an uncertain result. Use normal idempotency and CAS rules.

A checkpoint pins the old slots until completion, cancellation or failure. Freed slots are reused and coalesced. Peer installation builds a separate file and swaps it in only after the target journal publishes its recovery root. On restart the replica rebuilds from the verified snapshot and committed suffix, preserving any pending prepare. The file adds no second commit point. No local handles, callbacks or offsets are sent to a peer. This keeps Mirror as the only writer and avoids routing commands through a second database engine with independent revision semantics.

Inspect `checkpoint.catalog` for `backend` and `rows`. Disk mode adds `bytes` (allocated extent), `live_bytes` (active slots including padding), `pinned` and `cache_bytes` (application row cache only). Provision extra disk for holes, pinned slots, two live files during installation and the generations and staging described above. Directory listings omit the open unlinked files. The index, old backup exceptions, receipts, histories, Sync events, secondary indexes and in-flight results still use memory. These modes do not impose a constant total memory or disk bound.

Use the [isolated acceptance harness](../scripts/mirror_768/README.md) to measure the intended workload. Keep migration blocked until [#132](https://github.com/gsmlg-dev/concord/issues/132) and downstream capacity checks pass.

## Recovery and replication invariants

| Position | Meaning |
| --- | --- |
| C | Committed checkpoint boundary with full cursor (op, SHA-256 digest, owner) |
| K | Last committed Mirror op. A single K+1 prepare may exist |
| R | User revision. A maintenance commit can advance K without changing R |
| F | Highest compacted revision. Reads at or below F return a compaction error under the revision API |
| S | Local durable WAL sequence including hard-state records. Peers can have different S |
| G | Local immutable snapshot and manifest generation. Only its active WAL accepts appends |

Replica owns all local writes. It captures the Core v4 snapshot at C, the storage state at S including a pending append, and the current WAL offset. The format streams table rows in batches of up to 256 with a 1 MiB work target. A single row may exceed the target. Snapshot validation and encoding an individual large row can still block the replica. Final cutover replays and verifies the tail since S, copies it under a header binding G, S and snapshot digest, verifies its sealed prefix, then syncs files and directories before publishing CURRENT via synced temporary file, rename and parent sync. The active suffix uses per-frame checksums. Only after publication may obsolete generations be collected. The v1 manifest contains local storage state including identity, lineage, pending and sequence boundaries. The transfer format excludes these local fields.

On restart, validate CURRENT, manifest, checkpoint, WAL header, sealed boundary, contiguous sequence, identity, cursor, digest chain, command grammar and maintenance preconditions. Restore the authoritative state and apply C+1 through K exactly once. Preserve K+1 for ordinary recovery. Ignore unpublished staging. Missing or corrupt published files fail closed. Do not fall back to an older root. An interrupted initial migration has a generation-zero marker referring to the original WAL.

| Peer state or operation | Protocol action |
| --- | --- |
| Equal verified heads | Resolve prepares, durably record the shared anchor before rearming |
| Within retained log | Check the entire cursor, then install a bounded suffix batch |
| Behind C | Require exact confirmed or canonical lineage and active protocol on both sides |
| Before accept, suffix install or snapshot activation | Persist the peer's known cursor plus at most one possible next cursor before sending |
| Available accept | Remote commits. A lost response leaves the old anchor and a candidate until the commit is resolved |
| Paired accept | The acknowledgement proves a prepare only. Local commit precedes finalize. The committed response or observed durable head settles the candidate |
| Tentative candidate | Promote only if the local committed chain contains that exact digest. A discarded or replaced prepare supplies no ancestry proof |
| Peer behind a known acknowledgement, unknown fork, session or identity mismatch | Refuse automatic overwrite and admission |
| Snapshot received | Check size, digest, source session, proof, cursor, Core validation and monotonic R and F. Install using the target's local identity and sequence, invalidate the old session and keep it disarmed |

A peer streams at most four 1 MiB chunks per synchronization pass with one request outstanding. After four successful chunks it immediately schedules another pass through the coordinator mailbox, with fresh session and prefix checks. Failures and idle polls keep the normal interval. The receiver validates and syncs the logical stream, renames it into the unpublished generation and verifies its digest again. The local WAL, manifest and CURRENT publication barriers apply before the new projection serves. An active send temporarily defers new cuts. An interrupted transfer can continue at its verified in-process offset. After restart it starts again. Idle transfers expire after 30 seconds. A changed offer requires a new transfer. A peer can reject a valid user atom unknown to its VM under safe decoding. Sustained writes faster than suffix catch-up can delay convergence. The final local install is synchronous and temporarily holds old and new state. These are operational limits to test.

Artifact validation remains an application responsibility. A matching recovery stamp includes both sessions, the common head, artifact epochs and local dirty count. A stale completion cannot authorize a newly installed peer. The configured hook must validate live external data, including hashes, sizes and application generation. Metadata catch-up alone cannot establish physical blob integrity.

## Logical retention

Only the eligible owner schedules a versioned Mirror maintenance op. This is separate from frozen command versions 1 and 2. The op includes previous floor, target floor and bounded batch. F advances monotonically to at least R minus the configured window once caught up. The floor and remaining history form a persistent work queue. A derived ordered index selects the oldest eligible row per key and is rebuilt after restore. A value needed to answer an in-window read remains until its successor is at the boundary. An absence marker prevents resurrection until older rows are gone. Thus the bound depends on writes within the window, anchor rows and outstanding maintenance. A transaction can write multiple keys in a single revision.

Maintenance updates the ETS history view without publishing user mutations, incrementing user command counts or changing CAS tokens. Core keeps current records, TTL, leases, indexes, revision, history and receipts. The ordinary idempotency window of 100,000 records and 10,000 revisions remains finite. A duplicate during that window returns its original result. Reusing an opaque ID after expiry has no permanent exactly-once guarantee.

Sync event retention is independent. For checked local Mirror reads use `Concord.Sync.event_cursor/0` and `Concord.Sync.checked_changes/2`. A changed epoch or evicted revision requires resynchronization. A page cannot split a revision. The legacy event API remains available.

## Verification

See [the resource harness](https://github.com/gsmlg-dev/concord/tree/v3.3.0/scripts/mirror_768). The storage fault suite in `generation_test.exs` simulates publication failures, a lost rename, missing or damaged roots and sealed files, torn tails and ENOSPC. Process kills in the failover tests model abrupt VM death. Neither substitutes for real power loss. Four small WAL fixtures come from original 3.2.1 and 3.2.2 binaries with each command version. The generator takes a release tag without the v prefix and an output directory, run under that release. The real pair must also pass the NAS workload and the separate ESS multipart gate before deployment.
