# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [3.4.1] - 2026-12-31

### Fixed

- A stale Mirror peer now installs the verified, synced checkpoint stream
  directly. It retains its own identity, WAL sequence and publication barrier.
  Successful four-chunk batches resume after yielding to the mailbox.
- Reduce repeated peer probes on fully settled pairs. Report queue and
  replica timings for routing probes without caching eligibility.
- The disk catalog's default dirty checkpoint period increases from one
  minute to fifteen minutes. Explicit intervals and operation, WAL and
  manual triggers retain their existing behavior.

Use matching 3.4.1 umbrella packages. Existing checkpoint and WAL formats
are unchanged. Refs #132.

## [3.4.0] - 2026-12-30

### Added

- Mirror replicas can omit the two legacy ETS copies with
  `materialized_views: :compact` (#133).
- Set `catalog_backend: :ordered` to share one ordered in-memory tree or
  `:disk` to keep committed rows in a disposable local file with an in-memory
  key index (#134). Both modes stream the existing checkpoint format and
  expose local counters under `checkpoint.catalog`.

### Fixed

- A disarmed owner with a pending available write can now bring a stale
  peer up to the committed head before resolving the prepare (#134).

### Upgrade notes

- Defaults remain `:maps` and `:full`. The new catalog backends require
  checkpointing and select compact views. Disk mode requires a writable
  journal parent on a filesystem that supports unlinking open files.
  Recovery still uses the verified checkpoint and WAL. See the
  [operations guide](https://github.com/gsmlg-dev/concord/blob/v3.4.0/docs/mirror-checkpoint.md).
- Use matching 3.4.0 releases of all three umbrella packages. No WAL,
  snapshot version or command protocol migration is required.

## [3.3.1] - 2026-12-25

### Fixed

- With mirror checkpointing off, repeated single-key puts and transactions
  now validate only changed keys after the initial check (#131). States with
  leases or indexes still use full validation. Snapshot and WAL formats are
  unchanged.

## [3.3.0] - 2026-12-18

### Added

- Two-host mirrors can now checkpoint the journal, rotate the WAL and bound
  MVCC history (#129). A peer behind the retained log can recover from a
  verified snapshot. Command versions 1 and 2 remain supported.
- Inspect or request local checkpoints with `Concord.Engine.Mirror.checkpoint_status/0`
  and `checkpoint/0`. Use `Concord.Sync.event_cursor/0` and `checked_changes/2`
  to detect gaps when reading local mirror events.

### Upgrade notes

- Checkpointing is off by default. Back up both roots and upgrade both peers
  before enabling it. New WAL frames use v2 even with checkpointing disabled.
  Once negotiation persists a ready or active anchor, rollback requires a
  coordinated restore. See the [migration guide](https://github.com/gsmlg-dev/concord/blob/v3.3.0/docs/mirror-checkpoint.md).

## [3.2.2] - 2026-12-15

### Fixed

- Preserve Turso JOIN conditions on Ecto 3.15 and 3.14 (#126). On 3.15,
  joined reads could raise and joined `update_all` queries could modify
  unmatched rows. Review affected writes if you used joined updates on 3.15.
- Bind untyped date and time parameters in raw SQL, fragments and upserts
  using the same formats as Ecto schema fields (#125). UTC datetimes retain
  their `Z` suffix by default. The `:text_datetime` setting is also respected.

## [3.2.1] - 2026-12-12

### Fixed

- Support named inline Turso CHECK constraints in Ecto SQL 3.15 migrations
  through `Ecto.Adapters.Turso.Migration.add_with_check/3`. Use the helper when
  creating a table or adding a column in a reversible migration.

## [3.2.0] - 2026-11-30

### Added

- Add an opt-in synchronous two-host mirror for deployments with single-writer
  admission. Both host names serve the public API. The surviving eligible host
  can continue writes and synchronize the returning host from durable history.
  Applications can verify associated files before a replica becomes eligible.

## [3.1.19] - 2026-11-27

### Fixed
- Remove Elixir 1.20 compiler warnings by pinning the external bitstring size
  in Turso prefix bounds and allowing transient change-tracking metadata at
  the state-machine entry points. Change metadata remains excluded from returned
  state and persisted snapshots.

### Changed
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.19.

## [3.1.18] - 2026-11-17

### Fixed
- Restore FTS-enabled native builds on Rust 1.100.0 by upgrading the embedded
  Turso crates from 0.8.3 to the exact 0.9.0-pre.2 prerelease, which includes
  the upstream allocator-constructor fix. Keep cloud sync and FTS enabled.

### Changed
- Document Rust 1.100.0 as the tested source-build toolchain for ExTurso.
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.18.

## [3.1.17] - 2026-11-09

### Fixed
- Select current Turso list, prefix scan, and transaction range get/delete keys in
  unsigned byte order. UTF-8 keys stored as SQL TEXT no longer escape binary
  (BLOB) upper bounds, and non-UTF-8 keys are no longer omitted from prefixes.
  Add a covering byte-order index so key-only pages still avoid value reads.

### Added
- Admit node-local Turso `compare_and_swap/3` values up to 32 MiB logical and
  encoded size within the existing 64 MiB command limit. The optional
  `turso: [max_cas_value_bytes: bytes]` setting can lower that cap. VSR, Local,
  transactions and the immutable replicated command envelope keep their limits.

## [3.1.16] - 2026-11-08

### Fixed
- Keep periodic VSR statistics from scanning or serializing the entire store,
  avoiding metadata-size-dependent pauses in ordinary point reads. Maintain exact
  storage byte counts and bounded conflict diagnostics incrementally.
- Rebuild derived statistics at recovery boundaries while preserving exhaustive
  snapshot, admission and reconciliation validation and the existing snapshot format.

## [3.1.15] - 2026-11-07

### Changed
- Upgrade the E2E-only `http_fetch` dependency from 0.21.19 to 1.0.0-rc.4,
  together with its matching HTTP, TLS and QUIC packages. Preserve the existing
  dependency environment and runtime settings.
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.15.

## [3.1.14] - 2026-11-07

### Added
- Add `Concord.Turso.put_many_if/2` for delete-free conditional bulk publication.
  Evaluate transaction-style predicates and write only supplied exact-key pairs
  in one node-local transaction. Admit 500 total pairs including metadata, 16 MiB
  logical/encoded values and a 64 MiB logical/encoded command, subject to lower
  configured caps. Generic transaction and replicated protocol limits are unchanged.
- Share one publication revision across successful nonempty batches, preserving
  per-key create revisions, versions and history. Conflicts apply nothing; empty
  batches compare without advancing the revision. One timeout covers preparation,
  acquisition, readiness and SQL. Preserve known successful late native commit
  acknowledgements; reconcile uncertain outcomes before retrying.
- Cover full-capacity append with retained records, coherent historical reads,
  concurrent revision fencing, compression/admission limits and timeout rollback.

### Changed
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.14.

## [3.1.13] - 2026-11-06

### Fixed
- Clarify `Concord.KV.get/2` option precedence: a non-nil `:revision` returns
  the historical value even with `metadata: true`. Current point Records require
  a nil or omitted revision. Historical Records and their actual metadata are
  available through revision-bound lists; selected point values must use that
  same revision. Existing read behavior and engine-specific errors are preserved.
- Admit up to 501 total puts in Turso prefix replacement, allowing 500 transcript
  rows plus one related metadata row at a single revision. Generic batches remain
  capped at 500; value, command, predicate and lower configured limits still apply.

### Added
- Cover the read-option contract on Local, Turso and VSR, including compressed
  values, current Records, historical absence, and snapshot list metadata paired
  with selected point values across later updates and deletions.
- Verify full-capacity atomic publication, comparisons, retained-key history,
  shrinking/empty rewrites, complete historical snapshots and admission bounds.

### Changed
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.13.
- Set the default `:max_batch_size` admission setting to 501 for prefix replacement;
  generic APIs retain their immutable 500-pair limit. Explicit settings of 500 or
  less continue to constrain prefix replacement and must be raised to opt in.

## [3.1.12] - 2026-11-06

### Fixed
- Avoid retained-log canonicalization and request-index rebuilding for ordinary
  owned multi-voter read requests, read barriers and acknowledgements, including
  late acknowledgements. Preserve quorum checks, public-kernel state/effect
  parity, and exhaustive recovery, state-transfer and different-view validation.
- Preserve prior Turso records on ordinary and transactional touches. Earlier
  releases discarded these versions; upgrading cannot recover missing history.

### Added
- Support bounded Turso prefix/range pages at a committed `:revision`, in either
  lexical order with stable continuation. Resolve only matching candidates;
  key-only reads use covering metadata indexes without fetching values. TTL
  visibility remains based on the current wall clock. Capture revisions after
  upgrading all writers for complete snapshots; older reads use retained history.
- Add `Concord.Turso.replace_prefix/3` for one-revision atomic prefix replacement
  and explicit related puts, with transaction-style expected-state predicates.
  Admit up to 500 puts, 16 MiB logical/encoded values and a 64 MiB command subject
  to configured lower limits. Generic transaction limits and replicated command
  languages are unchanged. One timeout covers preparation, readiness and the
  transaction; known successful native commit acknowledgements are preserved.

### Changed
- Backfill value-free historical metadata and add byte-seek indexes during
  Turso readiness. Original record/history payloads and revision counters remain
  unchanged. Plan an upgrade window; projections and indexes add storage/write
  costs, and missing projections from older writers are repaired at readiness.
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.12.

## [3.1.11] - 2026-11-05

### Changed
- Upgrade the embedded `turso` and `turso_core` crates from 0.8.2 to 0.8.3,
  retaining cloud sync and full-text search support.
- Update `http_fetch` and its HTTP stack to 0.21.19, `rustler_precompiled` to
  0.10.1, Ecto to 3.14.3 and Decimal to 3.2.0.
- Refresh the locked devenv and Nixpkgs inputs.
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.11.

## [3.1.10] - 2026-10-30

### Fixed
- Preserve one finite Turso read budget across connection acquisition,
  database readiness, SQL and record decoding. Point, metadata and batch reads
  use one checked-out connection; every batch key shares the original deadline,
  and expiry stops subsequent SQL with a structured timeout.
- Carry the public value/metadata getter budget through decompression and reject
  success after expiry. Preserve value shapes, modification revisions, historical
  reads, consistency behavior and infinite timeouts. Native work or decoding
  already in progress can finish late and cannot be forcibly interrupted.

### Changed
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.10.

## [3.1.9] - 2026-10-28

### Fixed
- Share one finite Turso transaction deadline across connection acquisition,
  database readiness, application statements and pre-commit checks. An expired
  readiness budget cannot start the application transaction. Native work cannot
  be forcibly interrupted; timeout after admission is not proof of no effect,
  and a known successful native commit retains its acknowledgement.
- Enforce the original CAS deadline through validation, compression and engine
  admission, including queued Local and VSR commands.

### Added
- Support `order: :desc` for bounded prefix/range lists through reverse ordered
  seeks and Turso covering-index queries. Preserve sparse pagination, current
  visibility, Local/VSR historical reads and the ascending default.
- Add `Concord.KV.compare_and_swap/3` and convenience APIs for atomic revision
  comparisons with one new value, up to the normal 16 MiB logical value and
  64 MiB command limits. Return value-free committed or conflicting metadata;
  generic transactions and `update_if/3` retain their 1,000,000-byte limit.
  VSR CAS requires every replica to support command envelope 2 and explicit
  writer opt-in. The default remains 0; replay meanings for 0/1 are unchanged.
  Follow the documented reader-first rollout before enabling version 2.
- Support `queue: true` for Turso lists with a finite positive timeout. One
  deadline covers bounded admission, checkout, readiness and querying. Configure
  `list_queue_capacity` (default 64); overload returns an explicit error, and
  active native work retains capacity until cleanup finishes.

### Changed
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.9.
- Exercise both legacy and version-2 commands in three-node release tests,
  including large CAS values, competing writers, failover and durable restart.

## [3.1.8] - 2026-10-25

### Fixed
- Read Turso key-only pages from a covering metadata index without fetching or
  decoding stored values. Preserve record metadata and filter expired/deleted
  rows before page limits and continuation lookahead. Existing databases backfill
  the projection in a one-time transaction; original record/history blobs and
  revision counters remain unchanged. The projection and index add storage and
  write work proportional to metadata size.
- Apply one finite timeout budget across Turso list readiness and querying.
  All Turso list calls now fail promptly with `{:error, :timeout}` when the pool
  is busy, including with the default timeout or `:infinity`. Synchronous native
  work cannot be forcibly interrupted; finish large database upgrades before
  serving requests, using an infinite-timeout list call if needed.

### Changed
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.8.

## [3.1.7] - 2026-10-23

### Fixed
- Avoid retained-history conversions and applied-request index rebuilding for
  ordinary owned normal multi-voter writes and idle primary heartbeats. Reuse
  existing handlers for pipelined appends, Prepare/PrepareOk/Commit messages, and
  sequential or chained apply acknowledgements while preserving effect order.
  Keep exhaustive public validation and recovery, view-change, corruption, and
  exceptional-event checks. Cumulative acknowledgements may visit pending work;
  storage and wire formats remain unchanged.

### Changed
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.7.

## [3.1.6] - 2026-10-22

### Fixed
- Restore nested PID values for transient `Concord.Local` key-value writes,
  including conditional and batch operations. Keep replicated and Turso value
  validation strict, and reject local backup exports containing process references.
- Avoid retained-history scans and request-index rebuilding for ordinary ready
  singleton runtime writes using an owned transition closure and indexed in-memory
  logs. Preserve exhaustive pure-state validation, cold-path checks, effect ordering,
  and the existing canonical storage and wire formats. Pure protocol validation,
  multi-member replication, and state-machine work retain their existing costs.

### Changed
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.6.

## [3.1.5] - 2026-10-22

### Fixed
- Track affected compatibility ETS rows and observer records for atomic
  transactions, including selected branches, history deletion, leases, indexes,
  and idempotent outcomes. Use direct lookup for binary exact-key transaction
  deletes while preserving legacy selector equality and transaction semantics.
  Version-one representation admission and range/fanout/cache work retain their
  existing costs.
- Avoid retained-log traversal for ready singleton reads in the runtime that
  exclusively owns previously validated protocol state. Preserve complete
  validation for mutations, recovery, snapshots, non-ready states, multi-member
  reads, and caller-constructed states passed to the pure protocol API. No
  snapshot, compaction, persistence-format, or quorum change is required.

### Changed
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.5.

## [3.1.4] - 2026-10-20

### Fixed
- Update only affected compatibility ETS rows and observer records after ordinary
  VSR writes. Preserve bulk reconstruction and rebuild missing views; skip event
  construction when no dispatcher exists. Version-one representation admission
  retains its full-state safety scan.
- Bound ready singleton-read heap allocation with an untrusted derived request
  index verified against every retained applied log entry. Preserve corruption,
  duplicate-request, recovery, snapshot, and committed-prefix checks. Reads still
  traverse the retained log; the index uses memory proportional to retained
  applied requests and is excluded from storage and wire payloads.

### Changed
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.4.

## [3.1.3] - 2026-10-19

### Changed
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.3.
- Confirm that the quadratic committed-prefix validation reported in #98 was
  repaired in 3.1.2. Growing retained-log benchmarks verify linear validation
  while the existing corruption and committed-prefix safety tests still pass.

## [3.1.2] - 2026-10-19

### Fixed
- Validate VSR committed prefixes in linear time over retained log entries,
  skipping compacted history while preserving corruption and quorum checks.
- Make new backup checksums portable across independent VMs on the same OTP
  major release using versioned deterministic Erlang term encoding. Legacy
  checksum mismatches remain invalid; unknown checksum schemes are rejected.
- Share a single read timeout across VSR primary discovery, guarded reads,
  and redirects, returning structured errors when discovery times out.
- Seek prefix/range pages through maintained ordered indexes in the Local
  and VSR engines without materializing or sorting unrelated keys. Preserve
  ordering, revision reads, expiry, tombstones, and snapshot compatibility.

### Changed
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.2.

## [3.1.1] - 2026-10-14

### Changed
- Document ExTurso 3.1.0 as the minimum version for the large CHECK native
  stack repair and explain how Concord applications adopt the exact paired
  dependencies through their lockfiles.
- Clarify that existing CHECK definitions require an explicit migration or
  offline export/rebuild; historical migration edits only affect fresh schemas.
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.1.

## [3.1.0] - 2026-10-11

### Changed
- Upgrade the embedded `turso` and `turso_core` crates to 0.8.2, retaining
  cloud sync and full-text search support.
- Synchronize all three umbrella packages and exact Hex dependencies at 3.1.0.
- Require an explicit rebuild of FTS indexes created by older Turso versions,
  including 0.7.2, for the new FTS storage format. Base table rows are preserved;
  see the ExTurso README for the rebuild procedure.

### Fixed
- Run native Turso operations on Rust blocking workers with 8 MiB stacks so
  large, balanced JSON CHECK constraints do not overflow the BEAM scheduler
  stack. Turso's existing parser depth limit still applies to flat expressions.
- Recognize unique-constraint errors with or without a numeric SQLite suffix,
  preserving typed errors and transaction rollback after constraint failures.

## [3.0.6] - 2026-10-10

### Fixed
- Add a separate compatible legacy release path for Concord 2.4.1 and
  ExTurso 0.3.2, preserving the `ExTurso.*` API and narrowing Concord's
  dependency to the supported 0.3.x line.
- Build, publish, and verify precompiled legacy ExTurso NIFs for Linux amd64
  and arm64 musl, including package checksums and Alpine consumer checks.
  The current `Turso.*` packages continue to build their NIF from source.

## [3.0.5] - 2026-10-09

### Changed
- Refresh Hex dependencies, including the HTTP client packages to 0.17.1,
  and update the development environment inputs to use OTP 28.
- Synchronize all umbrella package versions and exact Hex requirements at 3.0.5.
- Publish every umbrella package to Hex.pm at the Concord release version.
- Version replicated Concord command envelopes while retaining replay support
  and frozen legacy semantics for the exact pre-versioning envelope. Unknown
  command schemas are rejected before they enter the replicated log.
- Reject executable and runtime-local terms from replicated commands, including
  anonymous index extractors, PIDs, ports, and references, even when hidden in
  a compressed value. Existing legacy index definitions remain readable long
  enough to drop by exact name. Version-one admission then requires explicit
  state-representation reconciliation before indexes are recreated with
  non-empty UTF-8 names of at most 255 bytes, declarative extractors, and a full
  reindex.
- Freeze version-one validation and logical size limits independently of local
  API settings. Compression cannot change value, transaction, or aggregate
  command admission; local limits may only lower the protocol maxima.
- Give each default VSR client process incarnation a cryptographically unique
  identity; use transaction idempotency keys for restart-safe write retries
  while their bounded replicated-cache entries are retained.
- Support fixed VSR configurations of one through six replicas with strict
  majority quorums.
- Add an explicit VSR benchmark for throughput and latency across every
  supported cluster size.
- Document that VSR prefix scans filter the authoritative state in `O(N)` time.
- Route VSR queries through quorum-confirmed linearizable read barriers without
  appending reads to the replicated log.
- Require `viewstamped_replication` 0.2.0 in Hex builds so packaged Concord
  includes the read-barrier and durable-recovery runtime used by Concord 3.

### Fixed
- Resolve shared E2E support sources with an absolute compile path.
- Accept `turso://` remote database URLs and normalize URL scheme case.
- Decode valid checksummed WAL records containing atoms that have not yet been
  loaded in a restarted VM, preserving committed application values.
- Retransmit uncommitted VSR prepares so dropped `Prepare` or `PrepareOk`
  messages cannot indefinitely stall a healthy quorum.
- Checksum version-two WAL/checkpoint lengths and fail closed on malformed,
  corrupt, or unsupported records, while retaining torn-tail recovery for
  incomplete version-two WAL records and read compatibility with complete
  version-one data. Version-two writes are gated behind
  `CONCORD_VSR_WAL_VERSION=2`; the default remains rollback-compatible version
  one and no automatic downgrade is attempted.
- Install a transferred state-machine snapshot and its matching VSR durable
  state crash-atomically; custom storage adapters must provide the same atomic
  callback instead of exposing either half independently.
- Reject malformed or unsupported Concord snapshot versions instead of
  normalizing them as legacy state.
- Preserve `:quorum_unavailable` and `:not_ready` errors instead of collapsing
  them into generic caller timeouts.
- Replay file-backed state machines from their snapshot without decreasing the
  durable applied-operation watermark during restart.
- Derive the VSR package version in the release workflow instead of repeatedly
  checking and skipping the already-published 0.1.0 release.

## [3.0.0-beta.0] - 2026-07-19

### Added
- Add the standalone `viewstamped_replication` application and use it as
  Concord's replicated runtime.
- Publish `viewstamped_replication` 0.1.0 as Concord's protocol runtime
  dependency.
- Publish the migrated `Turso.*` API as `ex_turso` 0.5.0 and use it for
  Concord's Turso engine.
- Add three-node VSR release tests for KV, MVCC, transactions, leases, engine
  isolation, primary failover, and strong reads.

### Changed
- Rebuilt the changelog with the full published package release history.
- Make Viewstamped Replication the only replicated engine in Concord 3.0.
- Require explicit, ordered membership for multi-node VSR configurations.

### Removed
- Remove the Ra runtime, dependency, configuration switch, test harness, and
  operational scripts. Concord 3.0 does not read or migrate Ra storage.

### Fixed
- Align source package metadata and installation docs with the released 2.x API package.
- Document embedded boot fixes for Ra default system startup, Prometheus opt-in
  metrics, disabled clustering, and restart from existing Ra data directories.
  Fixes #17.

## [2.0.1] - 2026-05-30

### Fixed
- Start the Ra default system before Concord cluster initialization so embedded
  host applications do not need to start `:ra` manually.
- Return actionable backup errors when the Ra cluster is not available.
- Disable the Prometheus exporter by default so embedded hosts do not crash on
  metrics port conflicts.
- Add a `:clustering` switch so single-node embedded deployments can disable
  libcluster.
- Restart existing Ra servers from persisted data directories during app startup.

## [2.0.0] - 2026-05-16

### Added
- Add the v2 KV and transaction API, including `Concord.KV`,
  `Concord.Txn`, prefix/range listing, revision metadata, conditional
  operations, leases, and sync/watch support.
- Add v2 design documentation for MVCC records, transactions, sync/watch,
  leases, validation, and agent coordination.
- Add a release-mode E2E test suite for distributed node validation.

### Changed
- Move long-form documentation into versioned `docs/v1` and `docs/v2`
  directories.
- Update README and E2E documentation for the release-based architecture.
- Simplify the library surface around the embedded database use case.

### Removed
- Remove out-of-scope Web, AuditLog, EventStream, Tracing, and Prometheus
  modules and dependencies from the core library.

### Fixed
- Fix Ra 3.0 query calls and MFA query argument order.
- Fix CI, Credo, Dialyzer, ETS ownership, and release test data cleanup issues.

## [1.1.0] - 2026-03-23

### Changed
- Upgrade Ra and related dependency constraints for Ra 3.0 compatibility.

### Fixed
- Fix Ra 3.0 API usage in the state machine query path and test helper.
- Fix formatting and Credo issues before publishing the package.

## [1.0.2] - 2026-03-22

### Changed
- Optimize prefix scans from `O(N)` to `O(log N + K)`.

### Removed
- Remove token authentication, RBAC, and multitenancy from the embedded
  database surface.

### Fixed
- Fix ETS match specification formatting and remaining formatter violations.

## [1.0.1] - 2026-03-09

### Changed
- Reorganize the README into focused documentation guides.
- Add the Concord database skill and supporting API, HTTP, and state-machine
  references.

### Fixed
- Address review findings around correctness, deterministic replay, snapshot
  coverage, backup behavior, documentation, and tests.
- Improve E2E network partition coverage and test workflow behavior.

## [1.0.0] - 2025-12-09

### Added
- Add multi-node E2E coverage using manually spawned Erlang nodes.
- Add cluster connection helper scripts for manual distributed testing.
- Add Spec Kit command templates and project scaffolding.
- Improve the Hex.pm release workflow.

### Changed
- Make the HTTP API opt-in by default.
- Replace LocalCluster-based E2E tests with manual node spawning for OTP 28.
- Update development environment dependencies and project documentation.

### Fixed
- Fix distributed test startup and cleanup issues.
- Fix cluster restart handling when the Ra system is not started.
- Disable Prometheus metrics by default.
- Fix Dialyzer and CI release workflow issues.

## [0.3.0] - 2026-03-09

### Changed
- Publish a 0.x package line from the post-v1.0 cleanup state.
- Include the V3 deterministic state-machine work and documentation cleanup
  from the 1.0.x line.

### Removed
- Remove token authentication, RBAC, and multitenancy features from the 0.x
  package line.

## [0.2.0] - 2025-10-30

### Added
- Add TTL support, bulk operations, configurable read consistency, conditional
  updates, secondary indexes, and query filtering.
- Add backup/restore, value compression, performance benchmarks, and
  production configuration documentation.
- Add the HTTP API, OpenAPI documentation, TLS support, Mix tasks, and
  certificate generation.
- Add Prometheus metrics, OpenTelemetry tracing, audit logging, CDC event
  streaming, RBAC, and multitenancy features.

### Fixed
- Fix test isolation, ETS initialization, API response, TTL, bulk operation,
  Credo, Dialyzer, and CI issues discovered while hardening the feature set.

## [0.1.3] - 2025-10-18

### Added
- Initial embedded distributed key-value store built on Raft.
- Add ETS-backed reads, core CRUD operations, cluster startup, configuration,
  documentation, tests, CI, and release workflow scaffolding.

### Fixed
- Add required Hex.pm package metadata.
- Fix early formatting, lint, coverage, and release workflow failures.

[Unreleased]: https://github.com/gsmlg-dev/concord/compare/v3.0.0-beta.0...HEAD
[3.1.1]: https://github.com/gsmlg-dev/concord/compare/v3.1.0...v3.1.1
[3.1.0]: https://github.com/gsmlg-dev/concord/compare/v3.0.6...v3.1.0
[3.0.0-beta.0]: https://github.com/gsmlg-dev/concord/compare/v2.0.1...v3.0.0-beta.0
[2.0.1]: https://github.com/gsmlg-dev/concord/compare/v2.0.0...v2.0.1
[2.0.0]: https://github.com/gsmlg-dev/concord/compare/v1.1.0...v2.0.0
[1.1.0]: https://github.com/gsmlg-dev/concord/compare/v1.0.2...v1.1.0
[1.0.2]: https://github.com/gsmlg-dev/concord/compare/v1.0.1...v1.0.2
[1.0.1]: https://github.com/gsmlg-dev/concord/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/gsmlg-dev/concord/compare/v0.2.0...v1.0.0
[0.3.0]: https://hex.pm/packages/concord/0.3.0
[0.2.0]: https://github.com/gsmlg-dev/concord/compare/v0.1.3...v0.2.0
[0.1.3]: https://github.com/gsmlg-dev/concord/releases/tag/v0.1.3
