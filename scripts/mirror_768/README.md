# Mirror storage acceptance under two 768 MiB limits

Use a disposable Linux Docker host with cgroup v2, private cgroup namespaces, memory and swap accounting, `memory.peak`, PSI, `/proc/self/smaps_rollup`, Bash and GNU `timeout`. The script creates a private internal network and two containers under distinct cgroups. It publishes no ports and uses no host mounts. Each replica uses its own random directory under the container's writable `/tmp`. Both containers and their test data are removed on exit.

Use a local, self-contained test image with a clean umbrella checkout as its working directory, Elixir/OTP on PATH, and this revision's test dependencies and applications compiled in `_build/test/lib/*/ebin`. Include the scripts in the image. Keep `/tmp` writable across container restarts. Do not include production data, cookies or service settings. The harness invokes Elixir directly, bypassing the image entrypoint and Mix compilation.

```bash
set -o pipefail
scripts/mirror_768/run.sh concord-test:local 2>&1 | tee mirror-smoke.log
IDLE_SECONDS=1800 scripts/mirror_768/run.sh concord-test:local 2>&1 | tee mirror-idle.log
```

Each run emits a run ID, image ID, timestamps, node architecture and per-phase observations. Save the image source revision with the logs. A nonzero exit includes diagnostics from both nodes. A successful run requires both nodes to pass both phases.

* The workload commits 2,000 overwrites of a single synthetic key through one writer with command version 2. Each node waits for replicated maintenance at floor 1,744 with at most 257 history rows, then explicitly checkpoints twice. Both generation WALs together must be smaller than the active WAL measured before checkpointing. The legacy WAL must be gone.
* The second start reuses only those container layers. Both nodes must recover the local value and revision 2,000, a fully checkpointed committed head, and the same retention bound. During the idle window WAL size must remain stable. The default ten-second smoke run reports CPU. Windows of at least 1,800 seconds also enforce average CPU of at most 3% of one core.
* Both phases require verified `memory.max=805306368`, `memory.swap.max=0`, zero OOM events and kills, final current memory at most 640 MiB and cgroup peak at most 704 MiB per node. Logs include sampled WAL, journal, history, request and file sizes, BEAM, RSS/PSS, GC, reductions, mailbox, CPU, I/O and memory pressure. The final memory reading is a sample. The kernel peak covers the phase up to the last check.

Running on one host covers the container memory contract for this synthetic storage case. For a separate amd64/arm64 NAS run, prepare native images from the same revision, one container per isolated test host. Reuse the creation arguments in `run.sh` with the same fresh test run ID and random test cookie on both hosts. Replace the local Docker network with a private test-only network resolving `mirror-a.test` and `mirror-b.test` to the respective test containers. Allow Erlang distribution only inside that network. Start both, collect each phase's exit and logs, restart the same two containers once, and remove only those test containers afterward. Missing kernel measurements leave the resource check unverified.

Record long churn, physical power loss, failover, ESS multipart and cross-architecture results separately. This workload sends no S3 traffic and cannot diagnose HTTP 503 responses.

## Local long history and snapshot test

From an umbrella root with compiled test dependencies, run `elixir -pa '_build/test/lib/*/ebin' scripts/mirror_768/soak.exs`. This uses random temporary files. Each of the three profiles runs 100,000 Core operations and 20 full snapshot codec round trips. The profiles use one key, 10,000 rotating keys and unique create/delete pairs. The script checks revisions, current values, history budgets, file digest and full snapshot equality. This test exercises neither per-write WAL sync nor the cgroup contract.

## Live catalog comparison for #132

Use a fresh VM per mode. From the compiled umbrella root, run the synthetic create-only workload with the same row generator, batch size and command version as [#132](https://github.com/gsmlg-dev/concord/issues/132).

```bash
export ERL_FLAGS='+S 2:2 +SDcpu 1 +SDio 1'
for mode in full compact ordered disk; do
  MIRROR_VIEWS=$mode MIRROR_ROWS=285840 elixir -pa '_build/test/lib/*/ebin' scripts/mirror_768/catalog.exs
done
```

Set `MIRROR_LIMIT_MIB` to require an externally configured cgroup v2 limit, a readable kernel peak and zero swap. The variable verifies the limit, it cannot impose one. Use separate cgroups for independent peaks. Start with 25,000 rows at 768 MiB and use 3 GiB for diagnostic runs at 285,840 rows. The full target at 768 MiB remains a separate acceptance gate. Always use disposable storage and allow room for one temporary stream file.

CI additionally measures the full compact catalog at 768 MiB with the experimental VM flag `+MMmcs 0` to isolate the cost of cached memory segments. A kernel OOM in this diagnostic is reported as a blocked capacity result in the job summary. Read that result separately from the required A/B checks. The diagnostic does not change runtime defaults or establish ESS headroom.

The script records the write phase, Core snapshot validation, stream encoding, decoding, process restore and full readback. It checks all values and modification revisions and verifies the stream digest. Compare digests within each order on the same runtime. Full and compact use map order. Ordered and disk use sorted keys, with the same v1 format. The writer exits before recovery. Both processes share the VM, page cache and cumulative peaks. Restore timing includes decoding and derived indexes. RSS and cgroup totals include overlapping costs. Do not sum them with ETS or BEAM bytes.

This experiment omits WAL, background workers, ESS and peer traffic. It cannot certify a cold VM restart, catch-up or the NAS migration. Keep the two-node resource test, failover suite and downstream ESS workload separate.

## Disk catalog and two-node acceptance

The catalog CI job also measures 285,840 rows with `+MMmcs 0` in independent no-swap cgroups. Ordered mode uses a 1,536 MiB diagnostic limit. Disk mode must finish at 512 MiB. Both must produce identical stream digests and restore every value and modification revision. The snapshot sample for these two modes covers setup. Row validation is included in the stream write time.

Run `bash scripts/mirror_768/pair.sh` from the compiled root on a disposable Linux host with systemd, cgroup v2 and permission to start transient units. Use a disk-backed runner temporary directory and allow several GiB of space. The script creates a unique directory, cookie, loopback EPMD and two fresh VMs per phase. It checks exactly 768 MiB, zero swap and no OOM events per VM. Each peer logs RSS, high water marks, cgroup current, peak, anonymous and file memory and Mirror storage counters. The flag `+MMmcs 0` is specific to this experiment. No runtime or admission defaults are relaxed.

The pair commits an initial 100-row transaction under paired writes. The secondary exits. The eligible writer creates the remaining rows in batches, waits for checkpoint completion during loading, leaves a final committed transaction beyond the cut and reads every key before halting. Both VMs start cold. The stale peer must refuse a write alone, then catch up beyond its old base through checkpoint transfer and WAL replay. Each node reads its own local replica and checks every value and revision. The workload uses command version 1. The failover suite separately checks version 2 CAS, lease deletion and role reversal. The harness measures capacity during controlled checkpoint pacing, not maximum sustained ingest.

For a small functional run without systemd use `bash scripts/mirror_768/pair.sh --local 1000`. Local mode cannot establish the cgroup limit. Neither run covers real ESS payloads, multipart uploads, physical NAS latency, power loss or external fencing. A high file-cache charge is not proof of application headroom. Check memory pressure and admission with the application running before any migration.
