defmodule Concord.MirrorFailoverTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @moduletag timeout: 90_000

  @hook_source """
  defmodule ConcordTestMirrorHook do
    @behaviour Concord.Engine.Mirror

    def tracks_key?(key), do: String.starts_with?(key, "artifact:")
    def before_commit(_publications, _leader), do: :ok

    def before_replicate(_publications, _leader) do
      case Application.get_env(:concord, :test_replication_hook, :ok) do
        {:pause, path} ->
          File.write!(path, "entered")
          receive do
            :continue_replication -> :ok
          end

        result ->
          result
      end
    end

    def recover_peer(_peer), do: Application.get_env(:concord, :test_recovery_hook, :ok)

    def put_paired(key, value) do
      Concord.Engine.Mirror.with_paired_writes(fn -> Concord.put(key, value) end)
    end
  end
  """

  test "either ingress commits on both hosts, survives loss, and catches up before taking over",
       %{tmp_dir: root} do
    token = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    first = :"a_#{token}@127.0.0.1"
    second = :"b_#{token}@127.0.0.1"

    a = boot(first, second, first, root, true)
    assert {:error, _} = call(a, Concord, :put, ["premature", "a", [timeout: 300]])

    b = boot(second, first, first, root, true)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)

    assert :ok = call(b, Concord, :put, ["overwritten", 1])
    assert :ok = call(a, Concord, :put, ["deleted", 1])
    assert {:ok, 1} = call(b, Concord, :get, ["deleted"])
    assert {:ok, 1} = call(a, Concord, :get, ["overwritten"])

    crash(a)
    assert_state(b, :degraded, second)

    txn = %{
      compare: [{:value, "overwritten", :==, 1}],
      success: [{:put, "overwritten", 2, %{}}, {:delete, {:key, "deleted"}, %{}}],
      failure: []
    }

    assert {:ok, %{succeeded: true, revision: revision}} = call(b, Concord.Txn, :commit, [txn])
    recovered_a = boot(first, second, first, root, false)
    assert_state(recovered_a, :mirrored, second)
    assert_state(b, :mirrored, second)
    assert :ok = call(recovered_a, Concord, :put, ["last_ack", 3])
    crash(b)

    assert_state(recovered_a, :degraded, first)
    assert {:ok, 3} = call(recovered_a, Concord, :get, ["last_ack"])
    assert {:error, :not_found} = call(recovered_a, Concord, :get, ["deleted"])

    assert {:ok, %{value: 2, mod_revision: ^revision}} =
             call(recovered_a, Concord.KV, :get, ["overwritten", [metadata: true]])

    assert :ok = call(recovered_a, Concord, :put, ["only_on_a", 4])
    crash(recovered_a)

    # Starting the older store alone must not expose its obsolete prefix.
    stale_b = boot(second, first, first, root, false)
    assert {:error, _} = call(stale_b, Concord, :get, ["only_on_a", [timeout: 300]])
    assert {:error, _} = call(stale_b, Concord, :put, ["split", 0, [timeout: 300]])
    current_a = boot(first, second, first, root, false)
    assert_state(stale_b, :mirrored, first)
    assert_state(current_a, :mirrored, first)
    assert {:ok, 4} = call(stale_b, Concord, :get, ["only_on_a"])
    assert {:error, :not_found} = call(stale_b, Concord, :get, ["split"])
  end

  test "only winning publications require artifacts and rejoin waits for recovery", %{
    tmp_dir: root
  } do
    {first, second} = names()
    a = boot(first, second, first, root, true, hook: true)
    b = boot(second, first, first, root, true, hook: true)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)

    assert :ok = set_hook(b, :test_replication_hook, {:error, :missing})

    assert {:error, {:mirror_artifacts_unavailable, :missing}} =
             call(b, Concord, :put, ["artifact:rejected", 1])

    assert {:error, :not_found} = call(a, Concord, :get, ["artifact:rejected"])

    txn = %{
      compare: [{:value, "guard", :==, "required"}],
      success: [{:put, "artifact:never-published", 1, %{}}],
      failure: []
    }

    assert {:ok, %{succeeded: false}} = call(b, Concord.Txn, :commit, [txn])

    crash(b)
    assert_state(a, :degraded, first)
    assert :ok = call(a, Concord, :put, ["artifact:degraded", 2])
    assert :ok = set_hook(a, :test_recovery_hook, {:error, :still_syncing})

    recovering_b = boot(second, first, first, root, false, hook: true)
    assert_state(recovering_b, :recovering, first)

    assert_eventually(fn ->
      {:ok, %{index: index}} = routing_status(a)
      match?({:ok, %{index: ^index, armed: false}}, routing_status(recovering_b))
    end)

    assert :ok =
             call(recovering_b, ConcordTestMirrorHook, :put_paired, ["regular_during_recovery", 3])

    assert {:ok, %{armed: false}} = routing_status(recovering_b)

    crash(a)
    assert_state(recovering_b, :recovering, nil)
    assert {:error, :cluster_not_ready} = call(recovering_b, Concord, :put, ["too_early", 4])

    recovered_a = boot(first, second, first, root, false, hook: true)
    assert_state(recovered_a, :mirrored, first)
    assert_state(recovering_b, :mirrored, first)
    assert {:ok, 2} = call(recovering_b, Concord, :get, ["artifact:degraded"])
    assert {:ok, 3} = call(recovered_a, Concord, :get, ["regular_during_recovery"])
  end

  test "a peer commit interrupted before the original leader's acknowledgement is recovered",
       %{tmp_dir: root} do
    interrupted_ack(root, false)
  end

  test "a new owner can checkpoint past an interrupted commit ACK", %{tmp_dir: root} do
    interrupted_ack(root, true)
  end

  defp interrupted_ack(root, checkpoint?) do
    opts = [hook: true, checkpoint: checkpoint?]
    {first, second} = names()
    a = boot(first, second, first, root, true, opts)
    b = boot(second, first, first, root, true, opts)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)
    checkpoint = Path.join(root, "hook-entered")
    assert :ok = set_hook(b, :test_replication_hook, {:pause, checkpoint})

    caller = self()

    spawn(fn ->
      result =
        try do
          call(a, Concord, :put, ["artifact:in-flight", 1])
        catch
          :exit, reason -> {:exit, reason}
        end

      send(caller, {:interrupted_write, result})
    end)

    assert_eventually(fn -> File.exists?(checkpoint) end)
    # A queued probe cannot reuse the previously healthy route.
    assert {:error, :timeout} = call(a, Concord.Engine.Mirror, :routing_status, [[timeout: 50]])

    replica = Concord.Engine.Mirror.Replica
    assert :ok = call(a, :sys, :suspend, [replica])
    assert :continue_replication = call(b, :erlang, :send, [replica, :continue_replication])

    assert_eventually(fn ->
      match?({:ok, %{head: {1, _, ^first}}}, call(b, replica, :call, [second, :info]))
    end)

    crash(a)
    assert_receive {:interrupted_write, result}, 5_000
    refute result == :ok

    assert_state(b, :degraded, second)
    assert {:ok, 1} = call(b, Concord, :get, ["artifact:in-flight"])
    assert :ok = call(b, Concord, :put, ["after_failover", 2])

    if checkpoint?, do: checkpoint_and_wait(b)

    restarted = boot(first, second, first, root, false, opts)
    assert_state(restarted, :mirrored, second)
    if checkpoint?, do: assert(replica_info(restarted).base >= 2)
    assert {:ok, 1} = call(restarted, Concord, :get, ["artifact:in-flight"])
    assert {:ok, 2} = call(restarted, Concord, :get, ["after_failover"])
  end

  test "an accepted paired prepare survives a lost finalize and a checkpoint jump", %{
    tmp_dir: root
  } do
    {first, second} = names()
    opts = [checkpoint: true, hook: true]
    a = boot(first, second, first, root, true, opts)
    b = boot(second, first, first, root, true, opts)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)
    before = replica_info(b).head
    hook = Path.join(root, "before-paired-accept")
    assert :ok = set_hook(b, :test_replication_hook, {:pause, hook})
    caller = self()

    spawn(fn ->
      result = call(a, ConcordTestMirrorHook, :put_paired, ["artifact:paired", 42])
      send(caller, {:paired_result, result})
    end)

    # Pause the owner before its local finish, then stop the peer between
    # fsync of the paired prepare and delivery of the owner's finalize.
    assert_eventually(fn -> File.exists?(hook) end)
    replica = Concord.Engine.Mirror.Replica
    assert :ok = call(a, :sys, :suspend, [replica])
    assert :continue_replication = call(b, :erlang, :send, [replica, :continue_replication])
    assert %{head: ^before, pending?: true, paired_origin: ^first} = replica_info(b)
    assert :ok = call(b, :sys, :suspend, [replica])
    assert :ok = call(a, :sys, :resume, [replica])
    assert_eventually(fn -> elem(replica_info(a).head, 0) == 1 end)
    crash(b)
    assert_receive {:paired_result, {:error, _}}, 5_000

    assert_state(a, :degraded, first)
    assert {:ok, 42} = call(a, Concord, :get, ["artifact:paired"])
    assert :ok = call(a, Concord, :put, ["later", 2])
    checkpoint_and_wait(a)

    assert %{lineage: %{confirmed: ^before, candidate: {:canonical, {1, _, ^first}}}} =
             replica_info(a)

    restarted = boot(second, first, first, root, false, opts)
    assert_state(restarted, :mirrored, first)
    assert %{pending?: false, base: 2} = replica_info(restarted)
    crash(a)
    assert_state(restarted, :degraded, second)
    assert {:ok, 42} = call(restarted, Concord, :get, ["artifact:paired"])
    assert {:ok, 2} = call(restarted, Concord, :get, ["later"])
  end

  test "an unconfirmed paired-only prepare does not commit when the owner continues alone",
       %{tmp_dir: root} do
    {first, second} = names()
    a = boot(first, second, first, root, true, hook: true)
    b = boot(second, first, first, root, true, hook: true)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)
    hook = ConcordTestMirrorHook
    assert :ok = call(b, hook, :put_paired, ["confirmed-maintenance", 1])

    checkpoint = Path.join(root, "paired-hook-entered")
    assert :ok = set_hook(b, :test_replication_hook, {:pause, checkpoint})
    caller = self()

    spawn(fn ->
      send(caller, {:paired_result, call(a, hook, :put_paired, ["artifact:unconfirmed", 2])})
    end)

    assert_eventually(fn -> File.exists?(checkpoint) end)
    crash(b)
    assert_receive {:paired_result, {:error, _reason}}, 5_000
    assert_state(a, :degraded, first)
    assert {:error, :cluster_not_ready} = call(a, hook, :put_paired, ["alone", 3])
    assert :ok = call(a, Concord, :put, ["ordinary", 4])
    assert {:error, :not_found} = call(a, Concord, :get, ["artifact:unconfirmed"])

    restarted = boot(second, first, first, root, false, hook: true)
    assert_state(restarted, :mirrored, first)
    assert {:ok, 1} = call(restarted, Concord, :get, ["confirmed-maintenance"])
    assert {:ok, 4} = call(restarted, Concord, :get, ["ordinary"])
    assert {:error, :not_found} = call(restarted, Concord, :get, ["artifact:unconfirmed"])

    crash(a)
    assert_state(restarted, :degraded, second)
    assert {:error, :cluster_not_ready} = call(restarted, hook, :put_paired, ["standby-alone", 5])
    assert :ok = call(restarted, Concord, :put, ["promoted-ordinary", 6])
  end

  test "a mixed pair stays on its original journal until both peers opt in", %{tmp_dir: root} do
    {first, second} = names()
    a = boot(first, second, first, root, true, checkpoint: true)
    b = boot(second, first, first, root, true)
    assert_state(a, :mirrored, first)
    assert :ok = call(a, Concord, :put, ["before-upgrade", 42])
    assert %{base: 0, lineage: nil} = replica_info(a)
    assert %{base: 0, lineage: nil} = replica_info(b)
    crash(b)

    upgraded = boot(second, first, first, root, false, checkpoint: true)
    assert_state(upgraded, :mirrored, first)
    assert_eventually(fn -> replica_info(a).base >= 1 and replica_info(upgraded).base >= 1 end)
    assert {:ok, 42} = call(upgraded, Concord, :get, ["before-upgrade"])
  end

  test "an authentic backup below the last peer acknowledgement cannot auto-rejoin", %{
    tmp_dir: root
  } do
    {first, second} = names()
    opts = [checkpoint: true]
    a = boot(first, second, first, root, true, opts)
    b = boot(second, first, first, root, true, opts)
    assert_state(a, :mirrored, first)
    assert :ok = call(a, Concord, :put, ["key", 1])
    old_head = replica_info(b).head
    crash(b)
    dir = Path.join(root, hd(String.split(Atom.to_string(second), "@")))
    backup = Path.join(root, "backup")
    File.cp_r!(dir, backup)

    b = boot(second, first, first, root, false, opts)
    assert_state(b, :mirrored, first)
    assert :ok = call(a, Concord, :put, ["key", 2])
    assert elem(replica_info(a).lineage.confirmed, 0) > elem(old_head, 0)
    crash(b)
    File.rename!(dir, Path.join(root, "current"))
    File.rename!(backup, dir)

    restored = boot(second, first, first, root, false, opts)
    assert_eventually(fn -> routing_status(restored) == {:error, :mirror_peer_rollback} end)
    assert %{armed: false, head: ^old_head} = replica_info(restored)
    assert {:error, :mirror_peer_rollback} = call(a, Concord, :put, ["key", 3])
  end

  test "v1 receipt, peer lineage and artifact eligibility survive a checkpoint jump and role reversal",
       %{tmp_dir: root} do
    opts = [checkpoint: true, hook: true]
    {first, second} = names()
    a = boot(first, second, first, root, true, opts)
    b = boot(second, first, first, root, true, opts)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)
    assert :ok = call(a, Concord, :put, ["guard", 1])
    old_head = replica_info(b).head
    crash(b)
    assert_state(a, :degraded, first)

    txn = %{
      compare: [{:mod_revision, "guard", :==, 1}],
      success: [{:put, "guard", 2, %{}}, {:put, "artifact:checkpoint", "descriptor", %{}}],
      failure: []
    }

    txn_opts = [idempotency_key: "checkpoint-request"]

    assert {:ok, %{succeeded: true, revision: 2} = receipt} =
             call(a, Concord.Txn, :commit, [txn, txn_opts])

    # More than a relay batch of incompressible pages forces resume by offset.
    payload = :crypto.strong_rand_bytes(2_500_000)
    assert :ok = call(a, Concord, :put, ["payload", payload])
    checkpoint_and_wait(a)
    assert :ok = call(a, Concord, :put, ["state", "checkpoint"])
    checkpoint_and_wait(a)
    assert replica_info(a).base > elem(old_head, 0)
    assert :ok = call(a, Concord, :put, ["state", "tail"])
    assert :ok = set_hook(a, :test_recovery_hook, {:error, :missing_bytes})

    joined = boot(second, first, first, root, false, opts)

    assert_eventually(fn ->
      info = replica_info(joined)
      info.base > elem(old_head, 0) and info.head == replica_info(a).head
    end)

    assert %{armed: false} = replica_info(joined)
    assert :ok = set_hook(a, :test_recovery_hook, :ok)
    assert_state(joined, :mirrored, first)
    crash(a)
    assert_state(joined, :degraded, second)
    assert {:ok, "tail"} = call(joined, Concord, :get, ["state"])
    assert {:ok, ^payload} = call(joined, Concord, :get, ["payload"])
    assert {:ok, ^receipt} = call(joined, Concord.Txn, :resolve, ["checkpoint-request"])
    assert {:ok, ^receipt} = call(joined, Concord.Txn, :commit, [txn, txn_opts])

    assert {:error, :idempotency_conflict} =
             call(joined, Concord.Txn, :commit, [%{txn | compare: []}, txn_opts])

    assert :ok = call(joined, Concord, :put, ["winner", "second"])
    checkpoint_and_wait(joined)
    crash(joined)

    stale_a = boot(first, second, first, root, false, opts)
    assert {:error, :cluster_not_ready} = call(stale_a, Concord, :put, ["unsafe", "no"])
    recovered_b = boot(second, first, first, root, false, opts)
    assert_state(recovered_b, :mirrored, second)
    assert_state(stale_a, :mirrored, second)
    crash(recovered_b)
    assert_state(stale_a, :degraded, first)
    assert {:ok, "second"} = call(stale_a, Concord, :get, ["winner"])
    assert {:ok, ^receipt} = call(stale_a, Concord.Txn, :resolve, ["checkpoint-request"])
  end

  test "compact views preserve Sync, ordered reads, leases and CAS across a mixed-mode rejoin",
       %{tmp_dir: root} do
    {first, second} = names()
    full = [checkpoint: true, command_version: 2, retain_revisions: 2]
    compact = Keyword.put(full, :materialized_views, :compact)
    a = boot(first, second, first, root, true, compact)
    b = boot(second, first, first, root, true, full)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)

    assert {:ok, cursor} = call(a, Concord.Sync, :event_cursor, [])
    assert {:ok, %{succeeded: true, revision: token}} = cas(b, "first", 0)

    assert_eventually(fn ->
      match?(
        {:ok, [%{key: "cas", type: :put}], _},
        call(a, Concord.Sync, :checked_changes, [cursor])
      )
    end)

    assert_compact_views(a)

    for table <- [:concord_store, :concord_current] do
      assert [{"cas", %{value: "first"}}] = call(b, :ets, :lookup, [table, "cas"])
    end

    crash(b)
    assert_state(a, :degraded, first)
    assert {:ok, %{succeeded: true, revision: current}} = cas(a, "second", token)
    assert {:ok, %{lease_id: id}} = call(a, Concord.Lease, :grant, [300])
    assert {:ok, _} = call(a, Concord.KV, :put, ["page/b", "two", [lease: id]])
    assert :ok = call(a, Concord, :put, ["page/a", "one"])
    assert_eventually(fn -> checkpoint_stats(a).compact_revision > 0 end)
    checkpoint_and_wait(a)
    assert_compact_views(a)
    assert call(a, :ets, :info, [:concord_history, :size]) == checkpoint_stats(a).history_count

    # The secondary restarts with a different local policy, behind the base.
    joined = boot(second, first, first, root, false, compact)
    assert_state(joined, :mirrored, first)
    assert replica_info(joined).base > 1
    assert_compact_views(joined)
    crash(a)
    assert_state(joined, :degraded, second)

    assert {:ok, [%{key: "page/a", value: "one"}], %{has_more: true}} =
             call(joined, Concord.KV, :list, [[prefix: "page/", limit: 1]])

    assert {:ok, [%{key: "page/b", value: "two"}], %{has_more: false}} =
             call(joined, Concord.KV, :list, [[range: {"page/a" <> <<0>>, "page0"}]])

    assert {:ok, %{succeeded: false, current_kv: %{mod_revision: ^current}}} =
             cas(joined, "stale", token)

    assert {:ok, _} = call(joined, Concord.Lease, :revoke, [id])
    assert {:error, :not_found} = call(joined, Concord, :get, ["page/b"])
    checkpoint_and_wait(joined)
    crash(joined)

    restored = boot(second, first, first, root, false, compact)
    assert_compact_views(restored)
    assert {:error, :cluster_not_ready} = call(restored, Concord, :put, ["unsafe", 1])
    other = boot(first, second, first, root, false, full)
    assert_state(restored, :mirrored, second)
    assert_state(other, :mirrored, second)
    assert {:ok, %{succeeded: true}} = cas(other, "fresh", current)
    assert {:ok, "fresh"} = call(restored, Concord, :get, ["cas"])
    assert_compact_views(restored)
    assert [{"cas", %{value: "fresh"}}] = call(other, :ets, :lookup, [:concord_current, "cas"])
  end

  defp assert_compact_views(peer) do
    for table <- [:concord_store, :concord_current] do
      assert :undefined == call(peer, :ets, :whereis, [table])
    end

    for table <- [:concord_history, :concord_leases, :concord_index_registry] do
      assert :undefined != call(peer, :ets, :whereis, [table])
    end
  end

  test "disk and ordered catalogs replay compact roots and exchange checkpoints across failover",
       %{tmp_dir: root} do
    {first, second} = names()
    opts = [checkpoint: true, command_version: 2, hook: true]
    compact = Keyword.put(opts, :materialized_views, :compact)
    disk = Keyword.put(opts, :catalog_backend, :disk)
    ordered = Keyword.put(opts, :catalog_backend, :ordered)
    a = boot(first, second, first, root, true, compact)
    b = boot(second, first, first, root, true, compact)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)
    assert {:ok, %{succeeded: true, revision: seed}} = cas(a, "seed", 0)

    assert_eventually(fn ->
      checkpoint_stats(a).active and not checkpoint_stats(a).in_progress
    end)

    checkpoint_and_wait(a)
    crash(b)
    assert_state(a, :degraded, first)
    assert {:ok, %{succeeded: true, revision: wal}} = cas(a, "from WAL", seed)
    assert checkpoint_stats(a).journal_entries > 0
    crash(a)

    # A cold disk projection rebuilds from the existing v4 cut and committed suffix.
    a = boot(first, second, first, root, false, disk)
    assert %{revision: ^wal, catalog: %{backend: :disk, live_bytes: bytes}} = checkpoint_stats(a)
    assert bytes > 0
    assert checkpoint_stats(a).interval_ms == 900_000
    assert {:error, :cluster_not_ready} = call(a, Concord, :put, ["unsafe", 1])
    b = boot(second, first, first, root, false, ordered)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)
    assert checkpoint_stats(b).catalog.backend == :ordered
    assert checkpoint_stats(b).interval_ms == 60_000
    assert_compact_views(a)
    assert_compact_views(b)
    assert {:ok, "from WAL"} = call(a, Concord, :get, ["cas"])
    assert {:ok, %{succeeded: false, current_kv: %{mod_revision: ^wal}}} = cas(b, "stale", seed)
    assert :ok = call(a, ConcordTestMirrorHook, :put_paired, ["artifact:paired", "accepted"])
    {before_jump, _, _} = replica_info(b).head
    crash(b)
    assert_state(a, :degraded, first)

    assert {:error, :cluster_not_ready} =
             call(a, ConcordTestMirrorHook, :put_paired, ["artifact:paired", "denied"])

    assert {:ok, %{succeeded: true, revision: cut}} = cas(a, "checkpoint", wal)
    checkpoint_and_wait(a)
    assert replica_info(a).base > before_jump
    assert {:ok, %{succeeded: true, revision: tail}} = cas(a, "tail", cut)

    # Jump from the disk owner to the ordered peer, then reverse the direction.
    joined = boot(second, first, first, root, false, ordered)
    assert_state(joined, :mirrored, first)
    assert replica_info(joined).base > before_jump
    {reverse_jump, _, _} = replica_info(a).head
    crash(a)
    assert_state(joined, :degraded, second)
    assert {:ok, "accepted"} = call(joined, Concord, :get, ["artifact:paired"])
    assert {:ok, "tail"} = call(joined, Concord, :get, ["cas"])
    assert {:ok, %{succeeded: true, revision: promoted}} = cas(joined, "promoted", tail)
    checkpoint_and_wait(joined)

    recovered = boot(first, second, first, root, false, disk)
    assert_state(recovered, :mirrored, second)
    assert replica_info(recovered).base > reverse_jump
    assert checkpoint_stats(recovered).catalog.live_bytes > 0
    crash(joined)
    assert_state(recovered, :degraded, first)
    assert {:ok, "promoted"} = call(recovered, Concord, :get, ["cas"])
    assert {:ok, %{succeeded: false}} = cas(recovered, "stale", tail)
    assert {:ok, %{succeeded: true}} = cas(recovered, "final", promoted)
  end

  test "a disk replica still cuts on pressure and rejoins across multiple transfer batches",
       %{tmp_dir: root} do
    {first, second} = names()
    opts = [checkpoint: true, catalog_backend: :disk, checkpoint_ops: 2]
    explicit = Keyword.put(opts, :checkpoint_interval_ms, 123_456)
    a = boot(first, second, first, root, true, opts)
    b = boot(second, first, first, root, true, explicit)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)
    assert checkpoint_stats(b).interval_ms == 123_456
    checkpoint_and_wait(a)
    crash(b)
    assert_state(a, :degraded, first)
    value = :crypto.strong_rand_bytes(3 * 1_048_576)
    assert :ok = call(a, Concord, :put, ["pressure", value])
    assert :ok = call(a, Concord, :put, ["tail", 1])

    assert_eventually(fn ->
      stats = checkpoint_stats(a)
      stats.base_op_number == stats.committed and stats.checkpoint_bytes > 4 * 1_048_576
    end)

    b = boot(second, first, first, root, false, explicit)
    assert_state(b, :mirrored, first)
    assert checkpoint_stats(b).base_op_number == checkpoint_stats(a).base_op_number
    crash(a)
    assert_state(b, :degraded, second)
    assert {:ok, ^value} = call(b, Concord, :get, ["pressure"])
    assert {:ok, 1} = call(b, Concord, :get, ["tail"])
  end

  @tag :cold_prepare
  test "a disarmed owner restores its committed prefix before resolving an available prepare",
       %{tmp_dir: root} do
    {first, second} = names()
    opts = [checkpoint: true, command_version: 2, catalog_backend: :disk]
    a = boot(first, second, first, root, true, opts)
    b = boot(second, first, first, root, true, opts)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)
    assert {:ok, %{succeeded: true, revision: rev}} = cas(a, "shared", 0)
    crash(b)
    assert_state(a, :degraded, first)
    assert {:ok, %{succeeded: true, revision: cut}} = cas(a, "cut", rev)
    checkpoint_and_wait(a)

    # Kill between durable prepare and local commit, without a paired peer.
    # The pending CAS is neither an ancestry proof nor part of the snapshot.
    %{head: head, base: base} = replica_info(a)
    command = {:compare_and_swap, "cas", "pending", cut, %{}}
    prepare = {:prepare, head, {:command, command, :available}}
    assert {:ok, _, false} = call(a, Concord.Engine.Mirror.Replica, :call, [first, prepare])
    crash(a)
    a = boot(first, second, first, root, false, opts)
    assert %{armed: false, pending?: true, head: ^head} = replica_info(a)
    assert {:error, :cluster_not_ready} = call(a, Concord, :put, ["unsafe", 1])
    assert checkpoint_stats(a).revision == cut
    b = boot(second, first, first, root, false, opts)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)

    for peer <- [a, b] do
      assert %{pending?: false, base: installed} = replica_info(peer)
      assert installed >= base
      assert checkpoint_stats(peer).revision == cut + 1
      assert {:ok, "pending"} = call(peer, Concord, :get, ["cas"])
    end

    assert {:ok, %{succeeded: false}} = cas(b, "stale", cut)
  end

  test "v2 CAS token survives a checkpoint, peer replacement and cold restart", %{tmp_dir: root} do
    opts = [checkpoint: true, command_version: 2]
    {first, second} = names()
    a = boot(first, second, first, root, true, opts)
    b = boot(second, first, first, root, true, opts)
    assert_state(a, :mirrored, first)
    assert {:ok, %{succeeded: true, revision: token}} = cas(a, "first", 0)
    crash(b)
    assert_state(a, :degraded, first)
    assert {:ok, %{succeeded: true, revision: current}} = cas(a, "updated", token)
    checkpoint_and_wait(a)
    crash(a)
    a = boot(first, second, first, root, false, opts)
    b = boot(second, first, first, root, false, opts)
    assert_state(b, :mirrored, first)
    assert replica_info(b).base >= 2
    crash(a)
    assert_state(b, :degraded, second)
    assert {:ok, %{succeeded: false, revision: ^current}} = cas(b, "stale", token)
    assert {:ok, %{succeeded: true, revision: next}} = cas(b, "new", current)
    assert next == current + 1
    assert :ok = call(b, Concord, :delete, ["cas"])
    assert {:ok, %{succeeded: true, revision: recreated}} = cas(b, "recreated", 0)
    assert recreated > next
    assert {:ok, %{succeeded: false}} = cas(b, "stale", current)
  end

  defp cas(peer, value, revision),
    do: call(peer, Concord.KV, :compare_and_swap, ["cas", value, [mod_revision: revision]])

  defp checkpoint_and_wait(peer) do
    {index, _, _} = replica_info(peer).head
    assert :ok = call(peer, Concord.Engine.Mirror, :checkpoint, [])
    assert_eventually(fn -> replica_info(peer).base >= index end)
  end

  defp replica_info(peer) do
    name = call(peer, :erlang, :node, [])
    {:ok, info} = call(peer, Concord.Engine.Mirror.Replica, :call, [name, :info])
    info
  end

  @tag timeout: 180_000
  test "2,000 overwrites bound both journals and histories across a cold pair restart",
       %{tmp_dir: root} do
    {first, second} = names()
    opts = [checkpoint: true, checkpoint_ops: 128, retain_revisions: 256]
    a = boot(first, second, first, root, true, opts)
    b = boot(second, first, first, root, true, opts)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)
    for n <- 1..2_000, do: assert(:ok == call(a, Concord, :put, ["fixed", n]))

    for peer <- [a, b] do
      assert_eventually(fn ->
        c = checkpoint_stats(peer)
        info = replica_info(peer)

        c.compact_revision == 1_744 and c.history_count <= 257 and not c.in_progress and
          info.lineage.confirmed == info.head and is_nil(info.lineage.candidate)
      end)

      assert checkpoint_stats(peer).generation >= 2
      checkpoint_and_wait(peer)
      stats = checkpoint_stats(peer)
      assert stats.revision == 2_000
      assert stats.journal_bytes == 0
      assert stats.journal_entries == 0
      assert stats.wal_bytes < 4_096
      assert stats.last_error == nil
      if System.get_env("CONCORD_MIRROR_REPORT"), do: IO.inspect(stats, label: "cold cut")
    end

    before_idle = Enum.map([a, b], &checkpoint_stats/1)

    for _ <- 1..10 do
      call(a, Concord.Engine.Mirror, :cleanup_periodically, [[]])
    end

    Process.sleep(500)
    assert Enum.map([a, b], &checkpoint_stats/1) == before_idle

    for host <- [first, second] do
      path = Path.join(root, hd(String.split(Atom.to_string(host), "@")))
      refute File.exists?(Path.join(path, "replica.wal"))
      assert length(Path.wildcard(Path.join(path, "*.wal"))) <= 2
    end

    crash(b)
    crash(a)
    a = boot(first, second, first, root, false, opts)
    b = boot(second, first, first, root, false, opts)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)

    for peer <- [a, b] do
      assert {:ok, 2_000} = call(peer, Concord, :get, ["fixed"])
      stats = checkpoint_stats(peer)
      assert stats.revision == 2_000 and stats.compact_revision == 1_744
      assert stats.history_count <= 257
      assert stats.base_op_number >= 2_000
    end
  end

  defp checkpoint_stats(peer) do
    call(peer, Concord.Engine.Mirror, :checkpoint_status, []).checkpoint
  end

  defp names do
    token = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    {:"a_#{token}@127.0.0.1", :"b_#{token}@127.0.0.1"}
  end

  defp boot(local, remote, primary, root, bootstrap?, opts \\ []) do
    [name, host] = local |> Atom.to_string() |> String.split("@")
    cookie = Path.basename(root) |> :erlang.phash2() |> Integer.to_charlist()

    {:ok, peer, ^local} =
      :peer.start(%{
        name: String.to_atom(name),
        host: String.to_charlist(host),
        longnames: true,
        connection: :standard_io,
        args: [~c"+S", ~c"2:2", ~c"+SDcpu", ~c"1", ~c"+SDio", ~c"1", ~c"-setcookie", cookie]
      })

    on_exit(fn -> if Process.alive?(peer), do: :peer.stop(peer) end)
    :ok = call(peer, :code, :add_paths, [:code.get_path()])
    path = Path.join(root, name)

    mirror_opts = [
      path: path,
      group: "test-pair",
      primary: primary,
      peer: remote,
      assume_single_writer: true,
      bootstrap: bootstrap?
    ]

    mirror_opts =
      Keyword.merge(
        mirror_opts,
        Keyword.take(opts, [
          :checkpoint,
          :command_version,
          :checkpoint_ops,
          :checkpoint_interval_ms,
          :retain_revisions,
          :catalog_backend,
          :materialized_views
        ])
      )

    mirror_opts =
      if Keyword.get(opts, :hook, false) do
        {:ok, _apps} = call(peer, Application, :ensure_all_started, [:elixir])
        [{module, _beam}] = call(peer, Code, :compile_string, [@hook_source])
        Keyword.put(mirror_opts, :replication_hook, module)
      else
        mirror_opts
      end

    :ok = call(peer, Application, :put_env, [:concord, :data_dir, path, [persistent: true]])
    :ok = call(peer, Application, :put_env, [:concord, :mirror, mirror_opts, [persistent: true]])
    {:ok, _} = call(peer, Application, :ensure_all_started, [:concord])
    peer
  end

  defp crash(peer) do
    ref = Process.monitor(peer)
    :ok = :peer.cast(peer, :erlang, :halt, [137])
    assert_receive {:DOWN, ^ref, :process, ^peer, _reason}, 5_000
  end

  defp call(peer, mod, fun, args), do: :peer.call(peer, mod, fun, args, 10_000)

  defp routing_status(peer), do: call(peer, Concord.Engine.Mirror, :routing_status, [[]])

  defp set_hook(peer, key, result), do: call(peer, Application, :put_env, [:concord, key, result])

  defp assert_state(peer, state, owner) do
    deadline = System.monotonic_time(:millisecond) + 10_000
    poll_state(peer, state, owner, deadline)
  end

  defp poll_state(peer, state, owner, deadline) do
    result = call(peer, Concord, :status, [[timeout: 500]])

    unless match?({:ok, %{state: ^state, leader: ^owner}}, result) do
      assert System.monotonic_time(:millisecond) < deadline,
             "expected #{state} with #{owner}, last status #{inspect(result)}"

      Process.sleep(50)
      poll_state(peer, state, owner, deadline)
    end
  end

  defp assert_eventually(check) do
    assert Enum.any?(1..100, fn _attempt ->
             if check.() do
               true
             else
               Process.sleep(25)
               false
             end
           end)
  end
end
