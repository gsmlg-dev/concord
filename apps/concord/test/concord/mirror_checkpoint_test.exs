defmodule Concord.MirrorCheckpointTest do
  use ExUnit.Case, async: false

  alias Concord.Engine.Mirror.{Checkpoint, Journal, Lineage, Replica}
  alias Concord.StateMachine.Core
  alias ViewstampedReplication.Storage.Generation

  @moduletag :tmp_dir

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
