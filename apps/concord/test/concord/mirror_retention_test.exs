defmodule Concord.MirrorRetentionTest do
  use ExUnit.Case, async: false

  alias Concord.Engine.Mirror.{Journal, Lineage, Replica, Retention}
  alias Concord.StateMachine
  alias Concord.StateMachine.Core
  alias Concord.StorageScope

  @window %{retain_revisions: 256, retention_batch_size: 59}

  test "2,000 overwrites compact in bounded batches and resume after a v4 snapshot" do
    machine =
      Enum.reduce(1..2_000, Core.init(), fn n, machine ->
        write(machine, {:put, "constant", n})
      end)

    assert map_size(machine.history) == 1_999
    :ok = StateMachine.materialize(machine)
    step = Retention.plan(machine, @window)
    assert %{changes: changes, machine: partial} = Retention.evaluate(step, machine)
    assert length(changes) == @window.retention_batch_size
    assert partial.compact_revision == 1_744
    assert partial.command_count == 2_000
    :ok = StateMachine.materialize(partial, changes)
    assert map_size(partial.history) == :ets.info(StorageScope.table(:history), :size)
    assert {:error, :mirror_stale_compaction} = Retention.validate(step, partial)
    assert {:ok, snapshot} = Core.snapshot(partial)
    refute Map.has_key?(snapshot.state, :statistics)
    assert {:ok, restored} = Core.restore(snapshot)
    compacted = drain(restored, @window)

    assert {:ok, 2_000} = query(compacted, {:get, "constant"})
    assert compacted.revision == 2_000
    assert compacted.command_count == machine.command_count
    assert map_size(compacted.history) <= 257
    assert compacted.history == drain(partial, @window).history
    assert {:ok, 1_745} = query(compacted, {:get, "constant", revision: 1_745})
    assert :idle = Retention.plan(compacted, @window)
    assert_sizes(compacted)

    for query <- [
          {:get, "constant", revision: 1_744},
          {:history, "constant", from_revision: 1_744},
          {:list, {:prefix, ""}, %{revision: 1_744}}
        ] do
      assert {:error, {:compacted, 1_744}} = query(compacted, query)
    end
  end

  test "retained reads match the reference at every step including deletions and recreation" do
    original =
      Core.init()
      |> write({:put, "k1", "first"})
      |> write({:put, "k2", "old"})
      |> write({:delete, "k2"})
      |> write({:put, "k3", "keep"})
      |> write({:put, "k4", "keep"})
      |> write({:put, "k2", "new"})
      |> write({:put, "k1", "second"})
      |> write({:delete, "k3"})

    config = %{retain_revisions: 5, retention_batch_size: 1}
    partial = Retention.evaluate(Retention.plan(original, config), original).machine
    compacted = drain(partial, config)
    assert compacted.history[{"k1", 1}].value == "first"
    refute Map.has_key?(compacted.history, {"k2", 3})

    for revision <- 4..8, machine <- [partial, compacted] do
      for key <- ["k1", "k2", "k3", "k4"] do
        get = {:get, key, revision: revision}
        assert query(original, get) == query(machine, get)
        history = {:history, key, from_revision: 4, to_revision: revision}
        assert query(original, history) == query(machine, history)
      end

      for order <- [:asc, :desc], selector <- [{:prefix, "k"}, {:range, "k1", "k4"}] do
        list = {:list, selector, %{revision: revision, limit: 2, order: order}}
        assert query(original, list) == query(machine, list)
      end
    end
  end

  test "lease membership, absolute TTL and expected-zero CAS survive the floor" do
    machine =
      Retention.attach(Core.init())
      |> write({:grant_lease, 60, %{}})
      |> write({:put, "leased", "value", %{lease: 1}})
      |> write({:put, "timed", "value", %{ttl: 10}})
      |> write({:put, "other", :value})
      |> drain(%{retain_revisions: 1})

    assert {:ok, snapshot} = Core.snapshot(machine)
    assert {:ok, restored} = Core.restore(snapshot)
    assert restored.leases == machine.leases
    assert restored.leases[1].keys == ["leased"]
    assert restored.current["timed"].expires_at == 11
    refute Retention.cleanup_due?(restored, 11_999)
    assert Retention.cleanup_due?(restored, 12_000)

    removed =
      restored
      |> Retention.attach()
      |> write({:revoke_lease, 1, %{}})
      |> write({:delete, "other"})
      |> drain(%{retain_revisions: 1, retention_batch_size: 1})

    assert removed.leases == %{}
    assert {:error, :not_found} = query(removed, {:get, "leased"})
    assert :none = :gb_trees.lookup("leased", removed.history_keys)
    command = {:compare_and_swap, "leased", :new, 0, %{}}
    assert {%{succeeded: true}, created, _} = execute(removed, command, 1_000, 2)
    assert {%{succeeded: false}, retry, []} = execute(created, command, 1_000, 2)
    assert retry.revision == created.revision
    assert_sizes(retry)
  end

  test "churn does not retain a tombstone for every key ever deleted" do
    original =
      Enum.reduce(1..500, Retention.attach(Core.init()), fn n, machine ->
        key = Integer.to_string(n)
        machine |> write({:put, key, n}) |> write({:delete, key})
      end)

    compacted = drain(original, %{retain_revisions: 1, retention_batch_size: 27})
    assert compacted.current == %{}
    assert map_size(compacted.history) == 2
    assert :gb_trees.size(compacted.history_keys) == 1
    assert :gb_trees.size(compacted.statistics.retention.garbage) == 1
    assert_sizes(compacted)
  end

  test "expiry hints follow touch, cleanup, replacement and the strict second boundary" do
    machine = Retention.attach(Core.init())
    refute Retention.cleanup_due?(machine, 100_000)
    machine = write(machine, {:put, "key", "one", %{ttl: 1}})
    refute Retention.cleanup_due?(machine, 2_999)
    assert Retention.cleanup_due?(machine, 3_000)
    machine = write(machine, {:touch, "key", 5})
    refute Retention.cleanup_due?(machine, 3_000)
    assert Retention.cleanup_due?(machine, 7_000)
    machine = write(machine, :cleanup_expired, 7_000)
    refute Retention.cleanup_due?(machine, 7_000)
    assert machine.current == %{}

    machine =
      machine
      |> write({:put, "key", "two", %{ttl: 1}})
      |> write({:put, "key", "permanent"})

    refute Retention.cleanup_due?(machine, 100_000)
    assert_sizes(machine)
  end

  test "v2 CAS and v1 transaction retry semantics survive compaction and restore" do
    spec = %{
      idempotency_key: "first",
      compare: [{:exists, "k", :==, false}],
      success: [{:put, "k", 1, %{}}, {:put, "k", 2, %{}}, {:put, "z", 3, %{}}]
    }

    {{:ok, original}, machine, _} = execute(Retention.attach(Core.init()), {:txn, spec})
    assert machine.current["k"].mod_revision == machine.current["z"].mod_revision

    machine =
      machine
      |> write({:delete, "k"})
      |> write({:put, "k", "again"})
      |> drain(%{retain_revisions: 1})

    assert {:ok, snapshot} = Core.snapshot(machine)
    assert {:ok, restored} = Core.restore(snapshot)
    restored = Retention.attach(restored)
    assert_sizes(restored)
    assert {{:ok, ^original}, retry, []} = execute(restored, {:txn, spec})
    assert :ok = Retention.admit(restored, retry, %{requests_max_bytes: 1})
    assert retry.revision == restored.revision
    conflicting = {:txn, %{spec | success: []}}
    assert {{:error, :idempotency_conflict}, _, []} = execute(restored, conflicting)

    stale = {:compare_and_swap, "k", "unexpected", original.revision, %{}}
    assert {%{succeeded: false}, unchanged, []} = execute(retry, stale, 1_000, 2)
    assert unchanged.revision == retry.revision
    correct = {:compare_and_swap, "k", "accepted", retry.revision, %{}}
    assert {%{succeeded: true}, changed, _} = execute(unchanged, correct, 1_000, 2)
    assert changed.revision == retry.revision + 1

    assert {:error, :mirror_history_limit} =
             Retention.admit(unchanged, changed, %{history_max_bytes: 1})

    assert_sizes(changed)
  end

  test "receipt admission counts only results still present after ordinary eviction" do
    first = {:txn, %{idempotency_key: "first", success: [{:put, "key", 1, %{}}]}}
    second = {:txn, %{idempotency_key: "second", success: [{:put, "key", 2, %{}}]}}
    initial = Retention.attach(Core.init())
    previous = write(initial, first)

    assert {:error, :mirror_requests_limit} =
             Retention.admit(initial, previous, %{requests_max_bytes: 6})

    # Advance R without touching the receipt cache. The frozen rule expires
    # receipts only on the next insertion, with a strict comparison.
    reference = %{previous | revision: 10_001}
    assert map_size(reference.requests) == 1
    next = write(reference, second)
    assert Map.keys(next.requests) == ["second"]
    assert_sizes(next)
    bytes = :erlang.external_size(next.requests)
    assert :ok = Retention.admit(reference, next, %{requests_max_bytes: bytes})

    assert {:error, :mirror_requests_limit} =
             Retention.admit(reference, next, %{requests_max_bytes: bytes - 1})

    {:ok, snapshot} = Core.snapshot(reference)
    {:ok, unindexed} = Core.restore(snapshot)
    assert write(unindexed, second).requests == next.requests
  end

  test "malformed or stale floor operations cannot execute" do
    for entry <- [
          {:mirror_compact, 2, 0, 1, 1},
          {:mirror_compact, 1, 0, 0, 1},
          {:mirror_compact, 1, 2, 1, 1},
          {:mirror_compact, 1, -1, 1, 1},
          {:mirror_compact, 1, 0, 1, 4_097},
          {:mirror_compact, 1, 0, 1, 0},
          {:mirror_compact, 1, 0, 1, :all}
        ] do
      assert {:error, :mirror_invalid_compaction} = Retention.validate(entry)
    end

    machine = write(Core.init(), {:put, "k", 1})

    assert {:error, :mirror_invalid_compaction} =
             Retention.validate({:mirror_compact, 1, 0, 1, 1}, machine)
  end

  @tag :tmp_dir
  test "owner rejects a stale plan before preparing or advancing the WAL", %{tmp_dir: dir} do
    {config, journal} = seeded_journal(dir, node())
    start_supervised!({Replica, config})
    head = Journal.head(journal)
    prepare = fn op -> Replica.call(node(), {:prepare, head, {:maintenance, op}}) end
    before = Replica.call(node(), :checkpoint_status).checkpoint

    assert {:error, :mirror_stale_compaction} = prepare.({:mirror_compact, 1, 1, 4, 3})
    assert {:error, :mirror_invalid_compaction} = prepare.({:mirror_compact, 1, 0, 6, 3})
    assert :error = Replica.call(node(), :prepared)
    assert before == Replica.call(node(), :checkpoint_status).checkpoint

    assert {:mirror_compact, 1, 0, 4, 3} = plan = Replica.call(node(), :maintenance)
    assert {:ok, entry, false} = prepare.(plan)
    assert {:ok, ^entry, false} = prepare.(plan)
    assert {:ok, :ok} = Replica.call(node(), {:finish, entry, true})
    assert {:error, :mirror_prepared_conflict} = Replica.call(node(), {:finish, entry, true})
    assert :idle = Replica.call(node(), :maintenance)

    assert {:error, :mirror_stale_compaction} =
             Replica.call(
               node(),
               {:prepare, Lineage.entry_cursor(entry),
                {:maintenance, {:mirror_compact, 1, 4, 4, 3}}}
             )
  end

  @tag :tmp_dir
  test "peer checks floor and chain, deduplicates a committed batch and replays once", %{
    tmp_dir: dir
  } do
    {config, journal} = seeded_journal(dir, :other)
    start_supervised!({Replica, config})
    {:ok, %{session: session}} = Replica.call(node(), :info)
    accept = fn entry -> Replica.call(node(), {session, {:accept, entry}}) end
    entry = Journal.maintenance_entry(journal, :other, {:mirror_compact, 1, 0, 4, 1})
    stale = Journal.maintenance_entry(journal, :other, {:mirror_compact, 1, 1, 4, 1})

    assert {:error, :mirror_stale_compaction} = accept.(stale)
    assert {:error, :mirror_divergent_history} = accept.(%{entry | op_number: 8})
    assert :ok = accept.(entry)
    assert :ok = accept.(entry)
    assert {:error, :mirror_divergent_history} = accept.(stale)

    assert %{committed: 7, revision: 6, compact_revision: 4, history_count: 4} =
             Replica.call(node(), :checkpoint_status).checkpoint

    stop_supervised!(Replica)
    start_supervised!({Replica, config})

    assert %{committed: 7, revision: 6, compact_revision: 4, history_count: 4} =
             Replica.call(node(), :checkpoint_status).checkpoint

    assert {:mirror_compact, 1, 4, 4, 3} = Replica.call(node(), :maintenance)
    assert {:error, :mirror_stale_session} = accept.(entry)
  end

  @tag :tmp_dir
  test "a valid digest cannot override the owner or floor during replay", %{
    tmp_dir: dir
  } do
    {config, journal} = seeded_journal(dir, node())
    other = Journal.maintenance_entry(journal, :other, {:mirror_compact, 1, 0, 4, 1})
    assert {:error, :mirror_invalid_entry} = Journal.prepare(journal, other)

    # Bypass the live Replica gate to model a structurally intact WAL with
    # an inconsistent expected floor. Reject even the uncommitted position.
    stale = Journal.maintenance_entry(journal, node(), {:mirror_compact, 1, 1, 4, 1})
    assert {:ok, prepared} = Journal.prepare(journal, stale)
    assert {:stop, :mirror_stale_compaction} = Replica.init(config)
    assert {:ok, _} = Journal.commit(prepared, stale)
    assert {:stop, {:mirror_invalid_replay, 7}} = Replica.init(config)
  end

  test "incremental validation checks replaced maps, leases and legacy state with or without retention" do
    for initial <- [Core.init(), Retention.attach(Core.init())] do
      machine = write(initial, {:put, "k", 1})
      assert Map.has_key?(machine.statistics, :checked_projection)

      for broken <- [
            %{machine | store: %{}},
            %{machine | current: %{}},
            %{machine | leases: %{1 => %{keys: ["orphan"]}}},
            %{machine | representation: :legacy}
          ] do
        assert {{:error, {:legacy_state_requires_reconciliation, _}}, ^broken, []} =
                 execute(broken, {:put, "other", 2})
      end

      indexed = %{machine | indexes: %{legacy: {:identity}}}

      assert {{:error, {:legacy_indexes_require_migration, [:legacy]}}, ^indexed, []} =
               execute(indexed, {:put, "other", 2})

      assert {:ok, snapshot} = Core.snapshot(machine)
      refute Map.has_key?(snapshot.state, :statistics)
      assert {:ok, restored} = Core.restore(snapshot)
      refute Map.has_key?(Retention.attach(restored).statistics, :checked_projection)
    end
  end

  defp seeded_journal(dir, primary) do
    config = %{
      path: dir,
      group: "retention",
      members: [node(), :other],
      local: node(),
      peer: :other,
      primary: primary,
      bootstrap: true,
      command_version: 1,
      checkpoint: true,
      checkpoint_ops: 100,
      checkpoint_bytes: 1_048_576,
      checkpoint_interval_ms: 60_000,
      retain_revisions: 2,
      retention_batch_size: 3,
      replication_hook: nil
    }

    {:ok, journal} = Journal.open(config)
    unsupported = Journal.maintenance_entry(journal, primary, {:mirror_compact, 1, 0, 4, 1})
    assert {:error, _} = Journal.prepare(journal, unsupported)

    journal =
      Enum.reduce(1..6, journal, fn n, current ->
        entry = Journal.entry(current, primary, 1_000, {:put, "key", n})
        {:ok, prepared} = Journal.prepare(current, entry)
        {:ok, committed} = Journal.commit(prepared, entry)
        committed
      end)

    {:ok, active} = Journal.put_lineage(journal, Lineage.installed(Journal.head(journal)))
    {%{config | bootstrap: false}, active}
  end

  defp write(machine, command, ms \\ 1_000) do
    {_result, next, _} = execute(machine, command, ms)
    next
  end

  defp execute(machine, command, ms \\ 1_000, version \\ 1) do
    context = Core.Context.new!(op_number: machine.command_count + 1, timestamp_ms: ms)
    Core.apply_with_changes(version, context, command, machine)
  end

  defp query(machine, query), do: Core.query(query, machine, %{timestamp_ms: 1_000})

  defp drain(machine, config) do
    case Retention.plan(machine, config) do
      :idle ->
        machine

      operation ->
        %{machine: next, changes: changes} = Retention.evaluate(operation, machine)
        assert length(changes) <= Map.get(config, :retention_batch_size, 256)
        drain(next, config)
    end
  end

  defp assert_sizes(machine) do
    stats = Retention.stats(machine)
    assert stats.history_bytes == :erlang.external_size(machine.history)
    assert stats.requests_bytes == :erlang.external_size(machine.requests)
  end
end
