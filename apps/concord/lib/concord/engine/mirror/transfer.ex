defmodule Concord.Engine.Mirror.Transfer do
  @moduledoc false

  alias Concord.Engine.Mirror.{Checkpoint, Journal, Lineage, Projection, Replica}
  alias ViewstampedReplication.Storage.{CheckpointStream, Generation}

  @chunk 1_048_576
  @idle_ms 30_000
  @temporary "mirror-transfer.recv.tmp"

  # A staging file has no durable progress cursor. Discard it after the local
  # recovery root has validated successfully, before accepting new requests.
  def discard_staging(config), do: discard(Path.join(config.path, @temporary))

  # All I/O remains in the replica. No coordinator, recovery task or peer obtains
  # a reference to the machine or a writable handle to its active generation.
  def handle(:release, %{transfer: %{role: :sending}} = state),
    do: {:reply, :ok, %{state | transfer: nil}}

  def handle(:release, state), do: {:reply, :ok, state}

  def handle({:offer, previous}, %{journal: journal} = state) do
    storage = journal.storage
    base = journal.log.base_op_number

    if Lineage.active?(journal.lineage) and Lineage.proves?(Lineage.canonical(journal), previous) and
         elem(previous, 0) < base do
      offer = %{
        format: 1,
        identity: journal.identity,
        source_session: state.session,
        previous: previous,
        cursor: Journal.cursor(journal, base),
        bytes: storage.checkpoint_bytes,
        digest: storage.checkpoint_digest
      }

      {:reply, {:ok, offer}, state}
    else
      reply_error(state, :mirror_unproven_history)
    end
  end

  def handle(
        {:read,
         %{
           source_session: session,
           identity: identity,
           cursor: cursor,
           bytes: size,
           digest: digest
         } = offer, offset},
        state
      )
      when is_integer(size) and size > 0 do
    storage = state.journal.storage

    with true <- is_nil(state.transfer) or match?(%{role: :sending}, state.transfer),
         true <- offset_valid?(offer, offset),
         true <- session == state.session,
         true <- identity == state.journal.identity,
         true <- cursor == Journal.cursor(state.journal, state.journal.log.base_op_number),
         true <-
           size == storage.checkpoint_bytes and digest == storage.checkpoint_digest,
         size = min(@chunk, offer.bytes - offset),
         {:ok, data} when byte_size(data) == size <-
           read_chunk(storage.checkpoint_path, offset, size) do
      {:reply, {:ok, data}, pin(state, offer)}
    else
      _ -> reply_error(state, :mirror_checkpoint_changed)
    end
  end

  def handle({:begin, offer}, state) do
    if eligible?(state, offer) do
      begin_receive(state, offer)
    else
      reply_error(state, :mirror_invalid_transfer)
    end
  end

  def handle(
        {:chunk, offer, offset, data},
        %{transfer: %{offer: offer, offset: offset} = transfer} = state
      )
      when is_binary(data) do
    if eligible?(state, offer) and offset_valid?(offer, offset) and
         byte_size(data) == min(@chunk, offer.bytes - offset) do
      append_chunk(state, transfer, data)
    else
      reply_error(state, :mirror_invalid_chunk)
    end
  end

  def handle({:install, offer}, %{transfer: %{role: :receiving, offer: offer} = transfer} = state) do
    with true <- eligible?(state, offer),
         true <- transfer.offset == offer.bytes,
         true <- :crypto.hash_final(transfer.hash) == offer.digest,
         :ok <- CheckpointStream.verify(temporary(state), offer.bytes, offer.digest),
         :ok <- verify_source(state, offer),
         {:module, _} <- Code.ensure_loaded(Concord.Txn.Result),
         {:module, _} <- Code.ensure_loaded(Concord.KV.Record) do
      receive_checkpoint(state, offer)
    else
      _ -> reset(state, :mirror_invalid_checkpoint)
    end
  end

  def handle(_action, state), do: reply_error(state, :mirror_stale_transfer)

  def expire(ref, %{transfer: %{timer: ref, touched_at: last}} = state) do
    remaining = last + @idle_ms - System.monotonic_time(:millisecond)

    if remaining > 0 do
      Process.send_after(self(), {:transfer_timeout, ref}, remaining)
      {:noreply, state}
    else
      if state.transfer.role == :receiving, do: discard_staging(state.config)
      {:noreply, %{state | transfer: nil}}
    end
  end

  def expire(_ref, state), do: {:noreply, state}

  # Pin only after the receiver has accepted the offer and a chunk has been
  # read. An already running checkpoint can supersede the offer once. New
  # checkpoints wait for release while ordinary writes retain their WAL cap.
  defp pin(%{transfer: %{role: :sending, offer: offer} = transfer} = state, offer) do
    %{state | transfer: %{transfer | touched_at: System.monotonic_time(:millisecond)}}
  end

  defp pin(state, offer) do
    %{state | transfer: new_transfer(:sending, offer)}
  end

  defp new_transfer(role, offer) do
    ref = make_ref()
    Process.send_after(self(), {:transfer_timeout, ref}, @idle_ms)
    %{role: role, offer: offer, timer: ref, touched_at: System.monotonic_time(:millisecond)}
  end

  # Recheck the donor independently before accepting the forward jump. A stale
  # session, revoked proof or a generation change must force a new offer.
  defp verify_source(state, offer) do
    request = {offer.source_session, {:transfer, {:offer, offer.previous}}}

    case Replica.call(state.config.peer, request, 1_500) do
      {:ok, ^offer} -> :ok
      _ -> {:error, :mirror_checkpoint_changed}
    end
  end

  defp eligible?(state, %{
         format: 1,
         cursor: {index, digest, owner},
         identity: identity,
         previous: previous,
         source_session: source,
         digest: checksum,
         bytes: bytes
       }) do
    journal = state.journal

    Lineage.active?(journal.lineage) and identity == journal.identity and
      Journal.head(journal) == previous and is_integer(index) and index > journal.committed and
      owner in journal.members and is_binary(source) and byte_size(source) == 16 and
      is_binary(digest) and byte_size(digest) == 32 and
      is_binary(checksum) and byte_size(checksum) == 32 and
      is_integer(bytes) and bytes > 0 and bytes <= state.config.checkpoint_max_bytes
  end

  defp eligible?(_state, _offer), do: false

  defp begin_receive(%{transfer: %{offer: offer, offset: offset}} = state, offer),
    do: {:reply, {:ok, offset}, state}

  defp begin_receive(state, offer) do
    path = temporary(state)

    with :ok <- discard(path),
         :ok <- File.write(path, "", [:binary, :exclusive]) do
      transfer =
        new_transfer(:receiving, offer)
        |> Map.merge(%{offset: 0, hash: :crypto.hash_init(:sha256)})

      {:reply, {:ok, 0},
       %{
         state
         | transfer: transfer,
           armed: false,
           paired_head: nil,
           artifact_epoch: state.artifact_epoch + 1
       }}
    else
      {:error, reason} -> reply_error(%{state | transfer: nil}, {:mirror_transfer_io, reason})
    end
  end

  defp offset_valid?(offer, offset),
    do: is_integer(offset) and offset >= 0 and offset < offer.bytes

  defp read_chunk(path, offset, size) do
    with {:ok, file} <- :file.open(String.to_charlist(path), [:read, :binary, :raw]) do
      try do
        :file.pread(file, offset, size)
      after
        :file.close(file)
      end
    end
  end

  defp append_chunk(state, transfer, data) do
    case File.write(temporary(state), data, [:binary, :append]) do
      :ok ->
        offset = transfer.offset + byte_size(data)

        next = %{
          transfer
          | offset: offset,
            hash: :crypto.hash_update(transfer.hash, data),
            touched_at: System.monotonic_time(:millisecond)
        }

        {:reply, {:ok, offset}, %{state | transfer: next}}

      {:error, reason} ->
        reset(state, {:mirror_transfer_io, reason})
    end
  end

  defp receive_checkpoint(state, offer) do
    # Keep the serving index intact until the new recovery root is durable.
    config = Projection.open(state.config)
    candidate = %{state | config: config}

    with {:ok, %{last_op_number: index, cursor: cursor} = snapshot} <-
           Generation.read_stream(
             temporary(state),
             config.checkpoint_max_bytes,
             Checkpoint.row_sharing(config)
           ),
         true <- index == elem(offer.cursor, 0) and cursor == offer.cursor,
         {:reply, :ok, _} = success <- install(candidate, snapshot) do
      :ok = Projection.close(state.config)
      success
    else
      {:stop, _, _, _} = stop ->
        stop

      {:reply, {:error, reason}, _} ->
        :ok = Projection.close(config)
        reset(state, reason)

      _ ->
        :ok = Projection.close(config)
        reset(state, :mirror_invalid_checkpoint)
    end
  end

  defp install(state, snapshot) do
    # This staging file was never a recovery root. Once decoded, drop it
    # before writing the target's generation, including its own sequence.
    with :ok <- discard(temporary(state)),
         {:ok, next} <-
           Replica.install_checkpoint(state, snapshot, Lineage.installed(snapshot.cursor)) do
      {:reply, :ok, %{next | transfer: nil}}
    else
      {:error, {:journal_io, _} = reason} -> {:stop, reason, {:error, reason}, state}
      {:error, reason} -> reset(state, reason)
    end
  end

  defp temporary(state), do: Path.join(state.config.path, @temporary)

  defp discard(path) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  defp reset(state, reason) do
    _ = discard(temporary(state))
    reply_error(%{state | transfer: nil}, reason)
  end

  defp reply_error(state, reason), do: {:reply, {:error, reason}, state}
end
