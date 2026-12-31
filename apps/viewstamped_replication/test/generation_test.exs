defmodule ViewstampedReplication.Storage.GenerationTest do
  use ExUnit.Case, async: true

  alias ViewstampedReplication.{Log, LogEntry}
  alias ViewstampedReplication.Storage.File, as: WAL
  alias ViewstampedReplication.Storage.Generation

  @moduletag :tmp_dir

  defp opts(path), do: [path: path, configuration_hash: "group", replica_id: :one]

  defp open(path, extra \\ []) do
    {:ok, state} = Generation.open(extra ++ opts(path))
    {:ok, _, state} = Generation.recover(state)
    state
  end

  defp recover(path, extra \\ []) do
    with {:ok, state} <- Generation.open(extra ++ opts(path)), do: Generation.recover(state)
  end

  defp entry(number, value \\ "v") do
    %LogEntry{
      op_number: number,
      request_number: number,
      client_id: :one,
      view_number: 0,
      operation: {:put, "key", value},
      metadata: %{mode: :paired}
    }
  end

  defp snapshot(base, rows \\ %{"key" => "v"}) do
    %{
      last_op_number: base,
      cursor: {base, "digest", :one},
      state_machine: %{
        version: 4,
        state: %{
          revision: base,
          store: rows,
          history: %{},
          current: rows,
          requests: %{<<"id">> => %{result: 17, cached_at: 2}}
        }
      }
    }
  end

  defp commit(storage, number) do
    {:ok, storage} = Generation.append(storage, entry(number))
    {:ok, storage} = Generation.set_commit_number(storage, number)
    storage
  end

  defp ready(ticket) do
    case Generation.continue_checkpoint(ticket, 1) do
      {:more, ticket} -> ready(ticket)
      {:ready, ticket} -> ticket
    end
  end

  test "a mixed legacy WAL migrates without renumbering and keeps the original during activation",
       %{tmp_dir: path} do
    {:ok, legacy} = WAL.open(opts(path))
    {:ok, legacy} = WAL.persist_hard_state(legacy, %{mirror_identity: {"group", :one}})
    {:ok, legacy} = WAL.append(legacy, entry(1))
    {:ok, legacy} = WAL.set_commit_number(legacy, 1)
    assert <<"VSRW", 1, _::binary>> = File.read!(legacy.wal_path)

    storage = open(path) |> commit(2)
    assert storage.sequence == 5
    legacy_data = File.read!(storage.wal_path)
    assert :binary.match(legacy_data, <<"VSRW", 2>>) != :nomatch
    {:ok, active} = Generation.checkpoint(storage, snapshot(2))
    assert active.wal_bytes == 52
    assert active.sequence == storage.sequence
    assert File.read!(legacy.wal_path) == legacy_data
    assert active.memory.snapshot == %{last_op_number: 2}
    assert {:ok, recovered, reopened} = recover(path)
    assert recovered.snapshot == snapshot(2)
    assert recovered.hard_state == legacy.memory.hard_state
    assert recovered.log == %Log{base_op_number: 2}
    assert reopened.generation == 1
    assert reopened.wal_bytes == 52
    assert {:ok, active} = Generation.checkpoint(commit(reopened, 3), snapshot(3))
    refute File.exists?(legacy.wal_path)
    assert active.sequence == 7
    assert {:ok, %{commit_number: 3}, _} = recover(path)
  end

  test "pending append at the capture sequence is restored before copied commits", %{
    tmp_dir: path
  } do
    storage = open(path) |> commit(1)
    {:ok, storage} = Generation.append(storage, entry(2))
    {:ok, ticket} = Generation.begin_checkpoint(storage, snapshot(1))
    assert {:more, ticket} = Generation.continue_checkpoint(ticket, 1)
    {:ok, storage} = Generation.set_commit_number(storage, 2)
    {:ok, storage} = Generation.persist_hard_state(storage, %{owner: :two})
    {:ok, storage} = Generation.append(storage, entry(3, "discarded"))
    {:ok, storage} = Generation.truncate_suffix(storage, 2)
    storage = commit(storage, 3)
    {:ok, storage} = Generation.append(storage, entry(4))
    {:ok, active} = Generation.finish_checkpoint(storage, ready(ticket))
    assert active.sequence == storage.sequence
    assert active.memory.commit_number == 3
    assert active.memory.log.base_op_number == 1
    assert {:ok, captured, reopened} = recover(path)
    assert captured.snapshot == snapshot(1)
    assert captured.commit_number == 3
    assert captured.log.entries == [entry(2), entry(3), entry(4)]
    assert captured.hard_state == %{owner: :two}
    assert reopened.wal_bytes == active.wal_bytes
    {:ok, active} = Generation.set_commit_number(reopened, 4)
    assert {:ok, %{commit_number: 4}, %{sequence: last}} = recover(path)
    assert last == active.sequence
  end

  test "an outstanding prepare stays invisible after a synchronous checkpoint", %{tmp_dir: path} do
    storage = open(path) |> commit(1)
    {:ok, storage} = Generation.append(storage, entry(2))
    {:ok, _} = Generation.checkpoint(storage, snapshot(1))
    assert {:ok, %{commit_number: 1, log: log}, reopened} = recover(path)
    assert log.entries == [entry(2)]
    {:ok, reopened} = Generation.truncate_suffix(reopened, 1)
    {:ok, reopened} = Generation.append(reopened, entry(2, "replacement"))
    {:ok, _} = Generation.set_commit_number(reopened, 2)
    assert {:ok, %{commit_number: 2, log: log}, _} = recover(path)
    assert log.entries == [entry(2, "replacement")]
  end

  test "transfer imports logical state only and binds it to the target", %{tmp_dir: path} do
    source = Path.join(path, "source")
    target = Path.join(path, "target")
    storage = open(source) |> commit(1) |> commit(2)
    {:ok, storage} = Generation.persist_hard_state(storage, %{local_only: "source"})
    {:ok, storage} = Generation.checkpoint(storage, snapshot(2))
    {:ok, logical} = Generation.read_stream(storage.checkpoint_path)
    assert logical == snapshot(2)
    assert File.stat!(storage.checkpoint_path).size == storage.checkpoint_bytes
    assert :crypto.hash(:sha256, File.read!(storage.checkpoint_path)) == storage.checkpoint_digest
    target_storage = open(target, replica_id: :two)
    {:ok, target_storage} = Generation.persist_hard_state(target_storage, %{local_only: "target"})
    {:ok, active} = Generation.checkpoint(target_storage, logical, %{lineage: :verified})
    assert active.sequence == target_storage.sequence
    assert {:ok, recovered, _} = recover(target, replica_id: :two)
    assert recovered.replica_id == :two
    assert recovered.snapshot == logical
    assert recovered.hard_state == %{local_only: "target", lineage: :verified}
    assert {:error, :replica_id_mismatch} = recover(target)

    assert {:error, :configuration_hash_mismatch} =
             recover(target, replica_id: :two, configuration_hash: "other")
  end

  defp stage(storage, snapshot) do
    path = Path.join(storage.directory, "mirror-transfer.recv.tmp")
    {:ok, bytes, digest} = Generation.write_stream(path, snapshot)
    {path, bytes, digest}
  end

  defp accept(snapshot), do: {:ok, %{lineage: :verified}, snapshot}

  test "staged installation keeps the verified stream and uses receiver-only metadata", %{
    tmp_dir: path
  } do
    storage = open(path, replica_id: :two) |> commit(1)
    {:ok, local} = Generation.persist_hard_state(storage, %{local_only: "target"})
    {:ok, pending} = Generation.append(local, entry(2, "uncommitted"))
    data = snapshot(3)
    {staged, bytes, digest} = stage(pending, data)
    inode = File.stat!(staged).inode

    assert {:ok, active, ^data} =
             Generation.install_staged(pending, bytes, digest, nil, &accept/1)

    refute File.exists?(staged)
    assert File.stat!(active.checkpoint_path).inode == inode
    assert active.checkpoint_digest == digest
    assert active.sequence == pending.sequence
    assert {:ok, restored, _} = recover(path, replica_id: :two)
    assert restored.snapshot == data
    assert restored.replica_id == :two
    assert restored.hard_state == %{local_only: "target", lineage: :verified}
    assert restored.log == %Log{base_op_number: 3}
    assert {:error, :replica_id_mismatch} = recover(path)
  end

  test "rejects invalid, stale, changed or over-limit staging without replacing CURRENT", %{
    tmp_dir: path
  } do
    {:ok, active} = Generation.checkpoint(commit(open(path), 1), snapshot(1))
    {staged, bytes, digest} = stage(active, snapshot(1))

    assert {:rejected, :invalid_snapshot} =
             Generation.install_staged(active, bytes, digest, nil, &accept/1)

    File.write!(staged, "unreadable")

    assert {:rejected, :invalid_checkpoint_stream} =
             Generation.install_staged(
               active,
               10,
               :crypto.hash(:sha256, "unreadable"),
               nil,
               &accept/1
             )

    File.rm!(staged)

    {^staged, bytes, digest} = stage(active, snapshot(2))
    small = %{active | max_checkpoint_bytes: bytes - 1}
    assert {:rejected, _} = Generation.install_staged(small, bytes, digest, nil, &accept/1)

    assert {:rejected, :bad_cursor} =
             Generation.install_staged(active, bytes, digest, nil, fn _ ->
               {:error, :bad_cursor}
             end)

    mutate = fn snapshot ->
      File.write!(staged, :binary.copy("X", bytes))
      accept(snapshot)
    end

    assert {:error, :checkpoint_checksum} =
             Generation.install_staged(active, bytes, digest, nil, mutate)

    assert {:ok, %{commit_number: 1}, %{generation: 1}} = recover(path)
    {_, bytes, digest} = stage(active, snapshot(2))
    assert {:ok, _, _} = Generation.install_staged(active, bytes, digest, nil, &accept/1)
    assert {:ok, %{commit_number: 2}, %{generation: 2}} = recover(path)
  end

  @stages [
    :snapshot_write,
    :snapshot_sync,
    :tail_write,
    :tail_sync,
    :manifest_write,
    :manifest_sync,
    :current_write,
    :current_rename,
    :directory_sync,
    :retire_old
  ]

  test "interrupted staged installation always recovers an intact local root", %{tmp_dir: root} do
    for stage <- @stages do
      path = Path.join(root, Atom.to_string(stage))
      {:ok, first} = Generation.checkpoint(commit(open(path), 1), snapshot(1))
      storage = commit(first, 2)
      hook = fn point -> if point == stage, do: {:error, :eio}, else: :ok end
      {_, bytes, digest} = stage(storage, snapshot(3))

      assert {:error, :eio} =
               Generation.install_staged(
                 %{storage | fault_hook: hook},
                 bytes,
                 digest,
                 nil,
                 &accept/1
               )

      assert {:ok, recovered, reopened} = recover(path)

      if stage in [:directory_sync, :retire_old] do
        assert reopened.generation == 2
        assert recovered.snapshot == snapshot(3)
        assert recovered.commit_number == 3
        assert recovered.hard_state == %{lineage: :verified}
      else
        assert reopened.generation == 1
        assert recovered.snapshot == snapshot(1)
        assert recovered.commit_number == 2
        assert recovered.log.entries == [entry(2)]
      end
    end
  end

  test "every interrupted cutover recovers the previous or the fully published root", %{
    tmp_dir: root
  } do
    for stage <- @stages do
      path = Path.join(root, Atom.to_string(stage))
      storage = open(path) |> commit(1)
      {:ok, first} = Generation.checkpoint(storage, snapshot(1))
      storage = first |> commit(2)
      hook = fn point -> if point == stage, do: {:error, :eio}, else: :ok end
      assert {:error, :eio} = Generation.checkpoint(%{storage | fault_hook: hook}, snapshot(2))
      assert {:ok, %{commit_number: 2} = recovered, reopened} = recover(path)

      if stage in [:directory_sync, :retire_old] do
        assert reopened.generation == 2
        assert recovered.snapshot == snapshot(2)
      else
        assert reopened.generation == 1
        assert recovered.snapshot == snapshot(1)
        assert recovered.log.entries == [entry(2)]
      end

      assert {:ok, _} = Generation.checkpoint(reopened, snapshot(2))
      assert {:ok, %{commit_number: 2}, _} = recover(path)
    end
  end

  test "a corrupt or missing published file never falls back to a valid older root", %{
    tmp_dir: root
  } do
    for damage <- [:root, :manifest, :snapshot, :wal, :missing_root, :missing_wal] do
      path = Path.join(root, Atom.to_string(damage))
      storage = open(path) |> commit(1)
      {:ok, first} = Generation.checkpoint(storage, snapshot(1))
      {:ok, next} = Generation.checkpoint(commit(first, 2), snapshot(2))
      _ = commit(next, 3)

      case damage do
        :root -> File.write!(Path.join(path, "CURRENT"), "bad")
        :manifest -> File.write!(Path.join(path, "mirror-2.manifest"), "bad")
        :snapshot -> File.write!(next.checkpoint_path, "bad")
        :wal -> File.write!(next.wal_path, "bad")
        :missing_root -> File.rm!(Path.join(path, "CURRENT"))
        :missing_wal -> File.rm!(next.wal_path)
      end

      assert {:error, _} = recover(path)
      if damage == :missing_wal, do: refute(File.exists?(next.wal_path))
      assert File.exists?(first.checkpoint_path)
    end
  end

  test "the sealed prefix cannot be lost as a torn v2 tail", %{tmp_dir: path} do
    storage = open(path) |> commit(1)
    {:ok, ticket} = Generation.begin_checkpoint(storage, snapshot(1))
    {:ok, active} = Generation.finish_checkpoint(commit(storage, 2), ready(ticket))
    data = File.read!(active.wal_path)
    torn = binary_part(data, 0, byte_size(data) - 1)
    File.write!(active.wal_path, torn)
    assert {:error, :invalid_generation_wal} = recover(path)
    assert File.read!(active.wal_path) == torn
  end

  test "capacity errors reserve completion and never repair by overwriting", %{tmp_dir: path} do
    small = open(path, max_checkpoint_bytes: 32, wal_hard_bytes: 1024) |> commit(1)
    assert {:error, :checkpoint_capacity} = Generation.checkpoint(small, snapshot(1))
    assert {:ok, %{commit_number: 1}, _} = recover(path)
    {:ok, storage} = Generation.checkpoint(open(path, wal_hard_bytes: 1024), snapshot(1))
    wal = File.read!(storage.wal_path)
    assert {:error, :wal_capacity} = Generation.append(storage, entry(2, :binary.copy("X", 2048)))
    assert File.read!(storage.wal_path) == wal
    assert {:error, :wal_capacity} = Generation.reserve(storage, entry(2), 1024)
    assert {:ok, %{commit_number: 1}, _} = recover(path)
  end

  test "staging is discardable, a transfer file is recognized and old generations are bounded",
       %{tmp_dir: path} do
    storage = open(path) |> commit(1)
    {:ok, ticket} = Generation.begin_checkpoint(storage, snapshot(1))
    :ok = Generation.cancel_checkpoint(ticket)
    assert {:ok, %{commit_number: 1}, _} = recover(path)

    active =
      Enum.reduce(2..24, storage, fn n, storage ->
        {:ok, active} = Generation.checkpoint(commit(storage, n), snapshot(n))
        assert length(File.ls!(path)) <= 7
        active
      end)

    assert active.generation == 23
    assert {:ok, %{commit_number: 24}, _} = recover(path)
    File.touch!(Path.join(path, "mirror-transfer.recv.tmp"))
    assert :ok = Generation.check_path(path)
    File.touch!(Path.join(path, "foreign"))
    assert {:error, :mirror_path_has_unexpected_files} = Generation.check_path(path)
  end

  test "sharing is confined to exactly equal decoded values", %{tmp_dir: path} do
    file = Path.join(path, "stream")
    data = snapshot(4, %{"key" => %{payload: [1, 2, 3]}})
    assert {:ok, bytes, _} = Generation.write_stream(file, data)

    reuse = fn
      :store, %{current: rows}, key -> Map.fetch!(rows, key)
      _, _, _ -> :wrong_value
    end

    assert {:ok, ^data} = result = Generation.read_stream(file, bytes, reuse)
    state = elem(result, 1).state_machine.state
    assert :erts_debug.same(state.current["key"], state.store["key"])

    assert {:ok, ^data} =
             Generation.read_stream(file, bytes, fn _, _, _ -> %{payload: [1.0, 2, 3]} end)

    File.write!(file, "extra", [:append])
    assert {:error, :invalid_checkpoint_stream} = Generation.read_stream(file, bytes + 5, reuse)
  end

  test "multi-block values round-trip and invalid rows are rejected", %{tmp_dir: path} do
    file = Path.join(path, "stream")
    data = snapshot(4, %{"large" => :binary.copy("abcd", 550_000)})
    assert {:ok, bytes, _} = Generation.write_stream(file, data)
    assert {:ok, ^data} = Generation.read_stream(file, bytes)
    assert {:error, :checkpoint_capacity} = Generation.read_stream(file, bytes - 1)
    File.write!(file, "trailing", [:append])
    assert {:error, :invalid_checkpoint_stream} = Generation.read_stream(file)
  end

  test "a simulated lost rename before parent sync leaves the original confirmed tail recoverable",
       %{tmp_dir: root} do
    for outcome <- [:lost, :visible] do
      path = Path.join(root, Atom.to_string(outcome))
      storage = open(path) |> commit(1)
      {:ok, active} = Generation.checkpoint(storage, snapshot(1))
      current = Path.join(path, "CURRENT")
      old_root = File.read!(current)
      active = commit(active, 2)

      hook = fn
        :directory_sync -> exit(:power_cut)
        _ -> :ok
      end

      assert :power_cut ==
               catch_exit(Generation.checkpoint(%{active | fault_hook: hook}, snapshot(2)))

      # Model both allowed outcomes of an unsynced directory rename. All
      # generation files were already synced before the interrupted operation.
      if outcome == :lost, do: File.write!(current, old_root)
      assert {:ok, %{commit_number: 2}, reopened} = recover(path)
      assert reopened.generation == if(outcome == :lost, do: 1, else: 2)
      _ = commit(reopened, 3)
      assert {:ok, %{commit_number: 3}, _} = recover(path)
    end
  end

  test "a late cancellation cannot unlink an already published snapshot", %{tmp_dir: path} do
    storage = open(path) |> commit(1)
    {:ok, ticket} = Generation.begin_checkpoint(storage, snapshot(1))
    ready = ready(ticket)
    assert {:ok, _} = Generation.finish_checkpoint(storage, ready)
    assert :ok = Generation.cancel_checkpoint(ready)
    assert {:ok, %{commit_number: 1}, _} = recover(path)
  end

  test "a staged row over budget and ENOSPC never publish partial state", %{tmp_dir: path} do
    storage = open(path) |> commit(1)
    {:ok, active} = Generation.checkpoint(storage, snapshot(1))
    active = commit(active, 2)
    limited = %{active | max_checkpoint_bytes: 512}
    large = snapshot(2, %{"key" => :binary.copy("a", 1024)})
    assert {:error, :checkpoint_capacity} = Generation.checkpoint(limited, large)
    refute File.exists?(Path.join(path, "mirror-2.snapshot"))

    hook = fn
      :manifest_write -> {:error, :enospc}
      _ -> :ok
    end

    assert {:error, :enospc} = Generation.checkpoint(%{active | fault_hook: hook}, snapshot(2))
    assert {:ok, %{commit_number: 2, log: log}, %{generation: 1}} = recover(path)
    assert log.entries == [entry(2)]
  end

  test "an ambiguous legacy frame and a complete corrupt frame are not repaired", %{tmp_dir: path} do
    {:ok, initial} = WAL.open(opts(path))
    {:ok, legacy} = WAL.append(initial, entry(1))
    bytes = File.read!(legacy.wal_path)
    torn = binary_part(bytes, 0, byte_size(bytes) - 1)
    File.write!(legacy.wal_path, torn)

    assert {:error, {:invalid_wal_record, 0, {:ambiguous_legacy_record, :payload}}} =
             recover(path)

    assert File.read!(legacy.wal_path) == torn
    File.write!(legacy.wal_path, torn <> <<Bitwise.bxor(:binary.last(bytes), 1)>>)
    assert {:error, {:invalid_wal_record, 0, :checksum_mismatch}} = recover(path)
    assert File.stat!(legacy.wal_path).size == byte_size(bytes)
  end
end
