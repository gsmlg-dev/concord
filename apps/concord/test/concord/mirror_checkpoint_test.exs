defmodule Concord.MirrorCheckpointTest do
  use ExUnit.Case, async: false

  alias Concord.Engine.Mirror.{Checkpoint, Journal, Lineage, Projection, Replica}
  alias Concord.StateMachine.Core
  alias Concord.StateMachine.Core.Catalog
  alias ViewstampedReplication.Storage.Generation

  @moduletag :tmp_dir

  def record_probe(_event, measurements, metadata, pid) do
    send(pid, {:probe, measurements, metadata})
  end

  test "a routing probe that expired in the queue reports latency and cannot grant admission" do
    handler = make_ref()
    event = [:concord, :mirror, :routing_status]
    :ok = :telemetry.attach(handler, event, &__MODULE__.record_probe/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
    request = {{:routing_status, System.monotonic_time() - 1}, Concord.Deadline.start(timeout: 0)}
    state = %{config: %{local: node()}}

    assert {:reply, {:error, :timeout}, ^state} =
             Concord.Engine.Mirror.Coordinator.handle_call(request, {self(), make_ref()}, state)

    assert_receive {:probe, m, %{outcome: :timeout}}
    assert m.queue_duration > 0
    assert m.duration == m.queue_duration + m.local_duration + m.peer_duration
  end

  for tag <- ["3.2.1", "3.2.2"], version <- [1, 2], mode <- [:full, :compact] do
    @tag tag_name: tag, command_version: version, views: mode
    test "recover #{tag} v#{version} with #{mode} views, cut the prefix and replay only the committed tail",
         context do
      config = Map.put(load_fixture(context), :materialized_views, context.views)
      assert {:ok, first} = Replica.init(config)
      assert first.journal.committed == 4 and first.machine.revision == 4
      assert first.machine.current["k"].value == 2
      assert first.machine.current["guard"].value == "value"
      assert first.machine.current["expires"].expires_at != nil
      assert map_size(first.machine.requests) == 1
      assert {:ok, old_prepare} = Journal.prepared(first.journal)
      assert old_prepare.metadata.mode == :paired
      refute Map.has_key?(first.machine.current, "pending")
      assert {:reply, {:error, :mirror_checkpoint_not_negotiated}, _} = Checkpoint.request(first)
      assert {:ok, journal} = Journal.discard_prepared(first.journal)

      assert {:ok, journal} =
               Journal.put_lineage(journal, Lineage.installed(Journal.head(journal)))

      assert {:ok, journal} = Journal.prepare(journal, old_prepare)
      assert {:reply, :ok, job} = Checkpoint.request(%{first | journal: journal})
      # The pending append predates the cut, the commit is newer than it.
      assert {:ok, journal} = Journal.commit(job.journal, old_prepare)
      next = Journal.entry(journal, :one, 1_700_000_000_006, {:put, "uncommitted", 43})
      assert {:ok, journal} = Journal.prepare(journal, next)
      done = drain(%{job | journal: journal})
      assert done.journal.log.base_op_number == 4
      assert done.journal.committed == 5
      assert {:ok, restarted} = Replica.init(config)
      assert restarted.machine.revision == 5
      assert restarted.machine.requests == first.machine.requests
      assert restarted.machine.current["expires"] == first.machine.current["expires"]
      assert restarted.machine.current["pending"].value == 42
      refute Map.has_key?(restarted.machine.current, "uncommitted")
      assert {:ok, ^next} = Journal.prepared(restarted.journal)
      assert Journal.head(restarted.journal) == Journal.head(done.journal)
      assert restarted.journal.journal_bytes == done.journal.journal_bytes
      assert {:error, {:mirror_compacted, 4}} = Journal.cursor(restarted.journal, 3)
      assert Journal.cursor(restarted.journal, 4) == Journal.head(first.journal)
      assert restarted.journal.storage.sequence == journal.storage.sequence
      assert {:error, :mirror_checkpoint_required} = Journal.open(%{config | checkpoint: false})

      assert {:reply, :ok, job} = Checkpoint.request(restarted)
      second = drain(job)
      assert second.journal.log.base_op_number == 5
      refute File.exists?(Path.join(config.path, "replica.wal"))
      assert {:ok, again} = Replica.init(config)
      assert {:ok, ^next} = Journal.prepared(again.journal)
      assert Core.snapshot(again.machine) == Core.snapshot(restarted.machine)
      assert {:ok, journal} = Journal.discard_prepared(again.journal)
      assert journal.journal_bytes == 0
    end
  end

  for tag <- ["3.2.1", "3.2.2"], version <- [1, 2] do
    @tag tag_name: tag, command_version: version
    test "disk migration of #{tag} v#{version} preserves the prepared op and can reopen as maps",
         context do
      original = load_fixture(context)
      config = Map.merge(original, %{catalog_backend: :disk, materialized_views: :compact})
      assert {:ok, first} = Replica.init(config)
      assert {:ok, pending} = Journal.prepared(first.journal)
      assert Catalog.get(first.machine.current, "pending") == nil
      assert %{rows: 3, live_bytes: n} = Projection.stats(first.config, first.machine)
      assert n > 0
      assert {:ok, journal} = Journal.discard_prepared(first.journal)

      assert {:ok, journal} =
               Journal.put_lineage(journal, Lineage.installed(Journal.head(journal)))

      assert {:ok, journal} = Journal.prepare(journal, pending)
      assert {:reply, :ok, job} = Checkpoint.request(%{first | journal: journal})
      assert {:ok, journal} = Journal.commit(job.journal, pending)
      done = drain(%{job | journal: journal})
      assert done.journal.log.base_op_number == 4
      :ok = Projection.close(done.config)
      assert {:ok, plain} = Replica.init(original)
      assert plain.machine.current["pending"].value == 42
      assert {:ok, disk} = Replica.init(config)
      assert Map.new(Catalog.entries(disk.machine.current)) === plain.machine.current
      assert disk.machine.requests === plain.machine.requests
      assert disk.machine.history === plain.machine.history
      assert disk.machine.revision == 5
      assert Journal.head(plain.journal) == Journal.head(disk.journal)
      :ok = Projection.close(disk.config)
    end
  end

  test "a checkpoint pins retired rows through replacement, discard and cancellation", %{
    tmp_dir: path
  } do
    config = %{
      path: path,
      local: node(),
      primary: node(),
      members: [node(), :peer],
      group: "pinned",
      peer: :peer,
      bootstrap: true,
      command_version: 2,
      catalog_backend: :disk,
      materialized_views: :compact,
      checkpoint: true,
      checkpoint_ops: 4096,
      checkpoint_interval_ms: 60_000,
      checkpoint_bytes: 16_777_216,
      replication_hook: nil
    }

    assert {:ok, first} = Replica.init(config)

    assert {:ok, journal} =
             Journal.put_lineage(first.journal, Lineage.installed(Journal.head(first.journal)))

    active = %{first | journal: journal}
    {entry, prepared} = prepare(active, "old")
    assert %{live_bytes: 0} = Projection.stats(prepared.config, prepared.machine)
    assert {:reply, {:ok, :ok}, old} = request(prepared, {:finish, entry, true})
    assert {:reply, :ok, cut} = Checkpoint.request(old)
    {_, discarded} = prepare(cut, "bad")
    assert {:reply, :ok, clean} = request(discarded, :discard_prepared)
    {entry, prepared} = prepare(clean, "new")
    assert {:reply, {:ok, :ok}, committed} = request(prepared, {:finish, entry, true})

    assert %{pinned: true, bytes: bytes, live_bytes: live} =
             Projection.stats(committed.config, committed.machine)

    assert bytes > live
    assert Catalog.get(old.machine.current, "key").value == "old"
    assert Catalog.get(committed.machine.current, "key").value == "new"
    done = drain(committed)
    refute Projection.stats(done.config, done.machine).pinned

    assert {:ok, %{state_machine: snapshot}} =
             Generation.read_stream(done.journal.storage.checkpoint_path)

    assert snapshot.state.current["key"].value == "old"
    assert {:reply, :ok, cut} = Checkpoint.request(done)
    assert %{checkpoint_job: nil} = Checkpoint.cancel(cut)
    refute Projection.stats(done.config, done.machine).pinned
    :ok = Projection.close(done.config)
    assert {:ok, restarted} = Replica.init(%{config | bootstrap: false})
    assert Catalog.get(restarted.machine.current, "key").value == "new"
    assert restarted.machine.revision == 2
    :ok = Projection.close(restarted.config)
  end

  defp prepare(state, value) do
    op = {:command, {:put, "key", value}, :available}

    assert {:reply, {:ok, entry, false}, next} =
             request(state, {:prepare, Journal.head(state.journal), op})

    {entry, next}
  end

  defp request(state, op), do: Replica.handle_call(op, {self(), make_ref()}, state)

  @tag tag_name: "3.2.2", command_version: 1
  test "admission protects generation zero and an oversized cut leaves a bootable WAL", context do
    config =
      Map.merge(load_fixture(context), %{wal_hard_bytes: 10_000, checkpoint_max_bytes: 128})

    assert {:ok, first} = Replica.init(config)
    assert {:ok, journal} = Journal.discard_prepared(first.journal)
    assert {:ok, journal} = Journal.put_lineage(journal, Lineage.installed(Journal.head(journal)))
    next = Journal.entry(journal, :one, 1_700_000_000_007, {:put, "more", 12})
    assert {:error, :wal_capacity} = Journal.prepare(journal, next)

    assert {:error, :mirror_journal_limit} =
             Journal.prepare(%{journal | journal_max_bytes: 1}, next)

    {:reply, _result, job} = Checkpoint.request(%{first | journal: journal})
    done = drain(job)
    assert done.checkpoint_error != nil
    assert done.journal.storage.generation == 0
    assert {:ok, restarted} = Replica.init(config)
    assert Journal.head(restarted.journal) == Journal.head(journal)
    assert Core.snapshot(restarted.machine) == Core.snapshot(first.machine)
  end

  @tag tag_name: "3.2.2", command_version: 2
  test "recovery discards an abandoned transfer only after validating the journal", context do
    config = load_fixture(context)
    path = Path.join(config.path, "mirror-transfer.recv.tmp")
    File.write!(path, "incomplete")
    assert {:stop, _} = Replica.init(%{config | group: "unrelated"})
    assert File.read!(path) == "incomplete"
    assert {:ok, _} = Replica.init(config)
    refute File.exists?(path)
  end

  @tag tag_name: "3.2.1", command_version: 1
  test "a missing active legacy WAL cannot be recreated by discard or restart", context do
    config = load_fixture(context)
    {:ok, journal} = Journal.open(config)
    wal = Path.join(config.path, "replica.wal")
    File.rm!(wal)
    assert {:error, {:journal_io, :enoent}} = Journal.discard_prepared(journal)
    assert {:error, :mirror_bootstrap_required} = Journal.open(config)
    refute File.exists?(wal)
  end

  test "compact recovery shares exact projections and preserves evidence of corruption",
       %{tmp_dir: path} do
    payload = %{items: Enum.to_list(1..100)}
    context = Core.Context.new!(op_number: 1, timestamp_ms: 1_700_000_000_000)
    {:ok, state} = Core.apply(context, {:put, "key", payload}, Core.init())
    {:ok, snapshot} = Core.snapshot(state)
    logical = %{state_machine: snapshot, last_op_number: 1}
    share = Checkpoint.row_sharing(%{materialized_views: :compact})
    assert is_nil(Checkpoint.row_sharing(%{}))
    assert is_nil(Checkpoint.row_sharing(%{materialized_views: :full}))

    file = Path.join(path, "valid")
    assert {:ok, bytes, _} = Generation.write_stream(file, logical)
    assert {:ok, decoded} = Generation.read_stream(file, bytes, share)
    assert decoded === logical
    assert {:ok, restored} = Core.restore(decoded.state_machine)
    assert :erts_debug.same(restored.current["key"].value, restored.store["key"].value)

    for {field, bad} <- [value: %{items: [1.0]}, expires_at: 1] do
      corrupt = put_in(logical.state_machine.state.store["key"][field], bad)
      file = Path.join(path, Atom.to_string(field))
      assert {:ok, bytes, _} = Generation.write_stream(file, corrupt)
      assert {:ok, decoded} = Generation.read_stream(file, bytes, share)
      assert decoded === corrupt

      assert {:error, {:invalid_snapshot, {:store_current_mismatch, "key"}}} =
               Core.restore(decoded.state_machine)
    end
  end

  defp load_fixture(%{tmp_dir: path, tag_name: tag, command_version: version}) do
    bytes =
      Path.expand("../fixtures/mirror/#{tag}-v#{version}.wal.b64", __DIR__)
      |> File.read!()
      |> String.trim()
      |> Base.decode64!()

    assert <<"VSRW", 1, _::binary>> = bytes
    File.write!(Path.join(path, "replica.wal"), bytes)

    %{
      path: path,
      group: "fixture",
      local: :one,
      primary: :one,
      members: [:one, :two],
      command_version: version,
      bootstrap: false,
      checkpoint: true,
      checkpoint_ops: 4_096,
      checkpoint_interval_ms: 60_000,
      checkpoint_bytes: 16_777_216,
      replication_hook: nil
    }
  end

  defp drain(%{checkpoint_job: nil} = state), do: state

  defp drain(%{checkpoint_job: {ref, _}} = state) do
    assert_receive {:checkpoint_chunk, ^ref}
    assert {:noreply, next} = Checkpoint.advance(state, ref)
    drain(next)
  end
end
