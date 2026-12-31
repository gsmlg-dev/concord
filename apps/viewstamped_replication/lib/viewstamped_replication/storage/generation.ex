defmodule ViewstampedReplication.Storage.Generation do
  @moduledoc """
  A single-writer, generation-based adapter for the two-host mirror.

  Only CURRENT publishes a new recovery root. The previous root remains usable
  until the new one and its directory entry have been synced. A published root
  is never silently replaced with a predecessor. The local manifest binds the
  logical snapshot, pending prepare, storage sequence and sealed WAL prefix.
  """

  alias ViewstampedReplication.{Log, LogEntry}
  alias ViewstampedReplication.Storage.{CheckpointStream, Memory}
  alias ViewstampedReplication.Storage.File, as: WAL

  @limit 512 * 1024 * 1024
  @wal_header 52
  @manifest_limit 256 * 1024 * 1024
  @generation_name ~r/\Amirror-([1-9][0-9]*)\.(snapshot|manifest|wal)\z/

  defdelegate persist_hard_state(storage, fields), to: WAL
  defdelegate set_commit_number(storage, number), to: WAL
  defdelegate truncate_suffix(storage, number), to: WAL
  defdelegate close(storage), to: WAL

  def write_stream(path, snapshot, limit \\ @limit),
    do: CheckpointStream.write(path, snapshot, limit)

  def read_stream(path, limit \\ @limit, share \\ nil),
    do: CheckpointStream.read(path, limit, [:safe], share)

  def check_path(path) do
    with {:ok, names} <- File.ls(path) do
      if Enum.all?(names, &known_file?(path, &1)),
        do: :ok,
        else: {:error, :mirror_path_has_unexpected_files}
    end
  end

  defp known_file?(directory, name) do
    valid =
      name in ["CURRENT", "CURRENT.tmp", "replica.wal", "mirror-transfer.recv.tmp"] or
        Regex.match?(@generation_name, name)

    valid and match?({:ok, %{type: :regular}}, File.lstat(Path.join(directory, name)))
  end

  def open(opts) do
    directory = opts |> Keyword.fetch!(:path) |> Path.expand()
    opts = Keyword.put_new(opts, :write_version, 2)

    with {:ok, root} <- read_root(directory),
         {:ok, storage} <- open_root(root, directory, opts) do
      {:ok,
       %{
         storage
         | verify_wal_size: true,
           max_checkpoint_bytes: Keyword.get(opts, :max_checkpoint_bytes, @limit),
           wal_hard_bytes: Keyword.get(opts, :wal_hard_bytes, :infinity),
           fault_hook: Keyword.get(opts, :fault_hook)
       }}
    end
  end

  defp read_root(directory) do
    path = Path.join(directory, "CURRENT")

    result =
      case File.lstat(path) do
        {:ok, %{type: :regular, size: 48}} -> File.read(path)
        {:ok, _} -> {:error, :invalid_generation_root}
        error -> error
      end

    case result do
      {:ok, <<"CMR1", g::64, digest::binary-size(32), crc::32>>} ->
        if :erlang.crc32(<<g::64, digest::binary>>) == crc,
          do: {:ok, {g, digest}},
          else: {:error, :invalid_generation_root}

      {:ok, _} ->
        {:error, :invalid_generation_root}

      {:error, :enoent} ->
        case File.ls(directory) do
          {:ok, names} ->
            if Enum.any?(names, &Regex.match?(@generation_name, &1)),
              do: {:error, :missing_generation_root},
              else: {:ok, :legacy}

          {:error, :enoent} ->
            {:ok, :legacy}

          error ->
            error
        end

      error ->
        error
    end
  end

  defp open_root(:legacy, _directory, opts), do: WAL.open(opts)

  defp open_root({0, <<0::256>>}, directory, opts) do
    with {:ok, _} <- File.stat(Path.join(directory, "replica.wal")), do: WAL.open(opts)
  end

  defp open_root({g, _}, directory, opts) when g > 0 do
    with {:ok, memory} <- Memory.open(opts) do
      {:ok,
       %WAL{
         directory: directory,
         generation: g,
         memory: memory,
         checkpoint_path: filename(directory, g, "snapshot"),
         wal_path: filename(directory, g, "wal"),
         write_version: 2
       }}
    end
  end

  defp open_root(_, _, _), do: {:error, :invalid_generation_root}

  def recover(storage, share \\ nil)

  def recover(%{generation: 0} = storage, _share), do: WAL.recover(storage)

  def recover(%{generation: g, directory: directory} = storage, share) do
    with {:ok, {^g, manifest_digest}} <- read_root(directory),
         {:ok, {^g, sequence, bytes, digest, memory, sealed_bytes, sealed_digest}} <-
           read_manifest(filename(directory, g, "manifest"), manifest_digest),
         :ok <- validate_checkpoint(storage, memory, bytes, digest),
         :ok <- verify_tail(storage.wal_path, g, sequence, digest, sealed_bytes, sealed_digest),
         {:ok, snapshot} <- CheckpointStream.read(storage.checkpoint_path, bytes, [], share),
         true <- snapshot.last_op_number == memory.log.base_op_number,
         {:ok, last, updated, valid_bytes} <-
           WAL.replay_wal(storage.wal_path, @wal_header, sequence, sequence, memory),
         true <- valid_bytes >= @wal_header + sealed_bytes,
         {:ok, recovered, updated} <- Memory.recover(updated),
         :ok <- WAL.truncate_tail(storage.wal_path, valid_bytes),
         :ok <- WAL.sync_directory(directory) do
      state = %{
        storage
        | sequence: last,
          wal_bytes: valid_bytes,
          memory: updated,
          checkpoint_bytes: bytes,
          checkpoint_digest: digest
      }

      {:ok, Map.merge(recovered, %{durable: true, snapshot: snapshot}), state}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_generation}
    end
  rescue
    _ in [KeyError, ArgumentError, FunctionClauseError, BadMapError] ->
      {:error, :invalid_generation}
  end

  defp validate_checkpoint(storage, %Memory{} = memory, bytes, digest) do
    cond do
      storage.memory.configuration_hash != memory.configuration_hash ->
        {:error, :configuration_hash_mismatch}

      storage.memory.replica_id != memory.replica_id ->
        {:error, :replica_id_mismatch}

      bytes > storage.max_checkpoint_bytes ->
        {:error, :checkpoint_capacity}

      memory.log.base_op_number != memory.commit_number ->
        {:error, :invalid_checkpoint_base}

      memory.applied_number != memory.commit_number ->
        {:error, :invalid_checkpoint_base}

      true ->
        with {:ok, _, _} <- Memory.recover(memory) do
          CheckpointStream.verify(storage.checkpoint_path, bytes, digest)
        end
    end
  end

  defp read_manifest(path, expected_digest) do
    with {:ok, %{size: size}} when size <= @manifest_limit <- File.stat(path),
         {:ok, data} <- File.read(path),
         true <- :crypto.hash(:sha256, data) == expected_digest,
         {{:mirror_manifest_v1, manifest}, ^size} <- :erlang.binary_to_term(data, [:used]) do
      {:ok, manifest}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_manifest}
    end
  rescue
    ArgumentError -> {:error, :invalid_manifest}
  end

  def reserve(storage, entry, additional_bytes \\ 0)
  # Legacy callers may still use unbounded append. Once enabled, the caller's
  # explicit preflight also protects generation zero until the first cut.
  def reserve(%{generation: 0}, _, 0), do: :ok
  def reserve(%{wal_hard_bytes: :infinity}, _, _), do: :ok

  def reserve(storage, %LogEntry{op_number: n} = entry, additional) when additional >= 0 do
    append = record_size(storage.sequence + 1, {:append, [entry]})
    commit = record_size(storage.sequence + 2, {:commit_number, n})
    discard = record_size(storage.sequence + 2, {:truncate_suffix, n - 1})

    if storage.wal_bytes + append + max(commit, discard) + additional <= storage.wal_hard_bytes,
      do: :ok,
      else: {:error, :wal_capacity}
  end

  defp record_size(sequence, action),
    do: 21 + :erlang.external_size({sequence, action}, [:deterministic])

  def append(storage, %LogEntry{} = entry) do
    with :ok <- reserve(storage, entry), do: WAL.append(storage, entry)
  end

  def checkpoint(storage, snapshot, hard_state \\ %{}) do
    with {:ok, ticket} <- begin_checkpoint(storage, snapshot, hard_state) do
      drain(storage, ticket)
    end
  end

  defp drain(storage, ticket) do
    case continue_checkpoint(ticket) do
      {:more, ticket} -> drain(storage, ticket)
      {:ready, ticket} -> finish_checkpoint(storage, ticket)
      error -> error
    end
  end

  def begin_checkpoint(storage, snapshot, hard_state \\ %{})

  def begin_checkpoint(storage, %{last_op_number: base} = snapshot, hard_state)
      when is_integer(base) and base >= storage.memory.commit_number and is_map(hard_state) do
    with {:ok, ticket} <- prepare_checkpoint(storage, base, hard_state),
         {:ok, writer} <-
           CheckpointStream.start(ticket.path, snapshot, storage.max_checkpoint_bytes) do
      {:ok, %{ticket | writer: writer}}
    end
  end

  def begin_checkpoint(_, _, _), do: {:error, :invalid_snapshot}

  # The staged bytes are the logical snapshot only. Derive the base from the
  # safe decoder and let the receiver validate the complete state before any
  # publication work. A rejected candidate leaves the serving root untouched.
  @doc false
  def install_staged(storage, bytes, digest, share, accept)
      when is_integer(bytes) and bytes > 0 and bytes <= storage.max_checkpoint_bytes and
             is_binary(digest) and byte_size(digest) == 32 and is_function(accept, 1) do
    path = Path.join(storage.directory, "mirror-transfer.recv.tmp")

    with {:ok, %{last_op_number: base} = snapshot}
         when is_integer(base) and base > storage.memory.commit_number <-
           read_stream(path, bytes, share),
         {:ok, hard_state, candidate} when is_map(hard_state) <- accept.(snapshot) do
      with {:ok, ticket} <- prepare_checkpoint(storage, base, hard_state),
           :ok <- sync_staged(path),
           :ok <- File.rename(path, ticket.path),
           :ok <- CheckpointStream.verify(ticket.path, bytes, digest),
           {:ok, next} <-
             finish_checkpoint(storage, Map.merge(ticket, %{bytes: bytes, digest: digest})) do
        {:ok, next, candidate}
      end
    else
      {:error, reason} -> {:rejected, reason}
      _ -> {:rejected, :invalid_snapshot}
    end
  end

  def install_staged(_, _, _, _, _), do: {:rejected, :invalid_snapshot}

  # The receiver appended chunks without syncing them. Sync the existing
  # inode before moving it and verify it under the final name. The common
  # publication barrier syncs the directory before replacing CURRENT.
  defp sync_staged(path) do
    with {:ok, io} <- :file.open(String.to_charlist(path), [:read, :write, :raw, :binary]) do
      result = :file.sync(io)
      with :ok <- :file.close(io), do: result
    end
  end

  defp prepare_checkpoint(storage, base, hard_state) do
    g = storage.generation + 1
    path = filename(storage.directory, g, "snapshot")

    with :ok <- require_current(storage),
         :ok <- prepare_root(storage),
         :ok <- collect(storage.directory, storage.generation),
         {:ok, memory} <- frozen_memory(storage.memory, base, hard_state),
         :ok <- fault(storage, :snapshot_write) do
      {:ok,
       %{
         writer: nil,
         verifier: nil,
         generation: g,
         path: path,
         memory: memory,
         sequence: storage.sequence,
         offset: storage.wal_bytes,
         original_commit: storage.memory.commit_number,
         extra_state: hard_state
       }}
    end
  end

  defp frozen_memory(memory, base, extra) do
    with {:ok, log} <- checkpoint_log(memory, base),
         {:ok, updated} <- Memory.persist_hard_state(memory, extra) do
      frozen = %{
        updated
        | log: log,
          snapshot: %{last_op_number: base},
          commit_number: base,
          applied_number: base
      }

      with {:ok, _, indexed} <- Memory.recover(frozen), do: {:ok, indexed}
    end
  end

  defp checkpoint_log(%{commit_number: base, log: log}, base) do
    Log.compact(log, base)
  end

  defp checkpoint_log(_memory, base), do: Log.new(base, [])

  def continue_checkpoint(ticket, max_rows \\ 256)

  def continue_checkpoint(%{writer: nil, verifier: verifier} = ticket, _) do
    case CheckpointStream.step_verify(verifier) do
      {:more, next} -> {:more, %{ticket | verifier: next}}
      :ok -> {:ready, %{ticket | verifier: nil}}
      error -> aborted(ticket, error)
    end
  end

  def continue_checkpoint(ticket, max_rows) do
    case CheckpointStream.step(ticket.writer, max_rows) do
      {:more, writer} ->
        {:more, %{ticket | writer: writer}}

      {:ok, bytes, digest} ->
        case CheckpointStream.start_verify(ticket.path, bytes, digest) do
          {:ok, verifier} ->
            {:more,
             Map.merge(ticket, %{writer: nil, verifier: verifier, bytes: bytes, digest: digest})}

          error ->
            aborted(ticket, error)
        end

      error ->
        aborted(ticket, error)
    end
  end

  defp aborted(ticket, error) do
    discard_unpublished(ticket)
    error
  end

  def cancel_checkpoint(%{writer: writer, verifier: verifier} = ticket) do
    if writer, do: CheckpointStream.cancel(writer)
    if verifier, do: CheckpointStream.cancel_verify(verifier)
    discard_unpublished(ticket)
    :ok
  end

  # A late cancel must not delete a generation that crossed the publication
  # barrier, even when the publishing caller never received the final ack.
  defp discard_unpublished(%{generation: next, path: path}) do
    case read_root(Path.dirname(path)) do
      {:ok, {g, _}} when g + 1 == next -> File.rm(path)
      _ -> :ok
    end
  end

  # The writer runs this barrier with its *current* state. The frozen memory
  # already contains a prepare at S, so the suffix may begin with its commit.
  def finish_checkpoint(storage, %{writer: nil, verifier: nil} = ticket) do
    g = ticket.generation
    directory = storage.directory
    wal = filename(directory, g, "wal")
    sealed = storage.wal_bytes - ticket.offset

    with true <- g == storage.generation + 1 and sealed >= 0,
         true <- ticket.path == filename(directory, g, "snapshot"),
         :ok <- require_current(storage),
         :ok <- fault(storage, :snapshot_sync),
         {:ok, %{type: :regular, size: bytes}} when bytes == ticket.bytes <-
           File.lstat(ticket.path),
         {:ok, memory} <- replay_tail(storage, ticket),
         :ok <- fault(storage, :tail_write),
         {:ok, sealed_digest} <- write_tail(storage, wal, ticket, sealed),
         :ok <- fault(storage, :tail_sync),
         :ok <- verify_tail(wal, g, ticket.sequence, ticket.digest, sealed, sealed_digest),
         :ok <- WAL.sync_directory(directory),
         {:ok, manifest_digest} <- publish_manifest(storage, ticket, sealed, sealed_digest),
         :ok <- publish_root(storage, g, manifest_digest),
         :ok <- collect(directory, g) do
      {:ok,
       %{
         storage
         | generation: g,
           memory: memory,
           write_version: 2,
           wal_path: wal,
           checkpoint_path: ticket.path,
           checkpoint_bytes: ticket.bytes,
           checkpoint_digest: ticket.digest,
           wal_bytes: @wal_header + sealed
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :stale_checkpoint}
    end
  end

  defp replay_tail(storage, ticket)
       when storage.sequence == ticket.sequence and storage.wal_bytes == ticket.offset do
    {:ok, ticket.memory}
  end

  defp replay_tail(storage, ticket) do
    with true <-
           ticket.original_commit == ticket.memory.commit_number and ticket.extra_state == %{},
         {:ok, last, memory, bytes} <-
           WAL.replay_wal(
             storage.wal_path,
             ticket.offset,
             ticket.sequence,
             ticket.sequence,
             ticket.memory
           ),
         true <- last == storage.sequence and bytes == storage.wal_bytes,
         {:ok, log} <- Log.compact(storage.memory.log, ticket.memory.commit_number),
         true <-
           memory.log == log and memory.commit_number == storage.memory.commit_number and
             memory.hard_state == storage.memory.hard_state do
      {:ok, memory}
    else
      {:error, _} = error -> error
      _ -> {:error, :stale_checkpoint}
    end
  end

  defp write_tail(storage, path, ticket, sealed) do
    if storage.wal_hard_bytes != :infinity and @wal_header + sealed > storage.wal_hard_bytes do
      {:error, :wal_capacity}
    else
      header = wal_header(ticket.generation, ticket.sequence, ticket.digest)

      with {:ok, io} <- :file.open(String.to_charlist(path), [:write, :exclusive, :binary, :raw]) do
        result =
          try do
            with :ok <- :file.write(io, header),
                 {:ok, hash} <- copy_prefix(storage.wal_path, ticket.offset, sealed, io),
                 :ok <- :file.sync(io) do
              {:ok, hash}
            end
          after
            :file.close(io)
          end

        result
      end
    end
  end

  defp verify_tail(path, g, seq, digest, sealed, hash)
       when is_integer(sealed) and sealed >= 0 and is_integer(seq) and seq >= 0 do
    header = wal_header(g, seq, digest)

    with {:ok, io} <- :file.open(String.to_charlist(path), [:read, :binary, :raw]) do
      try do
        with {:ok, ^header} <- :file.read(io, @wal_header),
             {:ok, ^hash} <- copy_blocks(io, sealed, nil, :crypto.hash_init(:sha256)) do
          :ok
        else
          _ -> {:error, :invalid_generation_wal}
        end
      after
        :file.close(io)
      end
    end
  end

  defp copy_prefix(path, offset, count, out) do
    with {:ok, io} <- :file.open(String.to_charlist(path), [:read, :binary, :raw]) do
      try do
        with {:ok, ^offset} <- :file.position(io, offset) do
          copy_blocks(io, count, out, :crypto.hash_init(:sha256))
        end
      after
        :file.close(io)
      end
    end
  end

  defp copy_blocks(_io, 0, _out, hash), do: {:ok, :crypto.hash_final(hash)}

  defp copy_blocks(io, count, out, hash) do
    case :file.read(io, min(count, 1024 * 1024)) do
      {:ok, data} ->
        with :ok <- write_block(out, data) do
          copy_blocks(io, count - byte_size(data), out, :crypto.hash_update(hash, data))
        end

      :eof ->
        {:error, :truncated_wal}

      error ->
        error
    end
  end

  defp write_block(nil, _data), do: :ok
  defp write_block(out, data), do: :file.write(out, data)

  defp publish_manifest(storage, ticket, sealed, sealed_digest) do
    g = ticket.generation

    manifest =
      {g, ticket.sequence, ticket.bytes, ticket.digest, Memory.canonical(ticket.memory), sealed,
       sealed_digest}

    data = :erlang.term_to_binary({:mirror_manifest_v1, manifest}, [:deterministic])

    with true <- byte_size(data) <= @manifest_limit or {:error, :manifest_capacity},
         :ok <- fault(storage, :manifest_write),
         :ok <-
           File.write(filename(storage.directory, g, "manifest"), data, [
             :binary,
             :sync,
             :exclusive
           ]),
         :ok <- fault(storage, :manifest_sync),
         :ok <- WAL.sync_directory(storage.directory) do
      {:ok, :crypto.hash(:sha256, data)}
    end
  end

  defp wal_header(g, sequence, digest),
    do: <<"CMW1", g::64, sequence::64, digest::binary-size(32)>>

  # Publishing a legacy marker first distinguishes an interrupted migration
  # from a missing CURRENT after the new binary has already confirmed writes.
  defp prepare_root(%{generation: 0} = storage),
    do: publish_root(%{storage | fault_hook: nil}, 0, <<0::256>>)

  defp prepare_root(_storage), do: :ok

  defp require_current(%{directory: directory, generation: g}) do
    case read_root(directory) do
      {:ok, :legacy} when g == 0 -> :ok
      {:ok, {^g, _}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :stale_checkpoint}
    end
  end

  defp publish_root(storage, generation, digest) do
    root = Path.join(storage.directory, "CURRENT")
    data = <<generation::64, digest::binary>>
    current = <<"CMR1", data::binary, :erlang.crc32(data)::32>>

    with :ok <- fault(storage, :current_write),
         :ok <- File.write(root <> ".tmp", current, [:binary, :sync]),
         :ok <- fault(storage, :current_rename),
         :ok <- File.rename(root <> ".tmp", root),
         :ok <- fault(storage, :directory_sync),
         :ok <- WAL.sync_directory(storage.directory),
         :ok <- fault(storage, :retire_old) do
      :ok
    end
  end

  defp collect(directory, current) do
    with {:ok, names} <- File.ls(directory) do
      names
      |> Enum.filter(&obsolete?(&1, current))
      |> remove_files(directory)
    end
  end

  defp obsolete?("replica.wal", current), do: current > 1

  defp obsolete?(name, current) do
    case Regex.run(@generation_name, name) do
      [_, number, _] -> String.to_integer(number) not in [current, current - 1]
      _ -> false
    end
  end

  defp remove_files([], _directory), do: :ok

  defp remove_files(names, directory) do
    with :ok <-
           Enum.reduce_while(names, :ok, fn name, :ok ->
             case File.rm(Path.join(directory, name)) do
               :ok -> {:cont, :ok}
               error -> {:halt, error}
             end
           end) do
      WAL.sync_directory(directory)
    end
  end

  defp filename(directory, g, suffix), do: Path.join(directory, "mirror-#{g}.#{suffix}")

  defp fault(%{fault_hook: nil}, _stage), do: :ok
  defp fault(storage, stage), do: storage.fault_hook.(stage)
end
