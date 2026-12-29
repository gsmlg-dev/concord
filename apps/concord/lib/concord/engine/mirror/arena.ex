defmodule Concord.Engine.Mirror.Arena do
  @moduledoc false

  # Disposable backing for one replica. Only the owner reads or writes the raw
  # descriptor. The journal is the sole recovery source, even after an I/O error.
  # Live references are held by the caller. ETS holds counters and holes only.
  @enforce_keys [:io, :slots]
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{io: :file.io_device(), slots: :ets.tid()}
  @opaque row :: {non_neg_integer(), pos_integer(), non_neg_integer()}

  @spec open!(Path.t()) :: t()
  def open!(directory) do
    name = ".concord-arena-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    path = Path.join(directory, name)

    case :file.open(String.to_charlist(path), [:raw, :binary, :read, :write, :exclusive]) do
      {:ok, io} ->
        # Unlink before writing any data. The OS releases the file on owner exit.
        case File.rm(path) do
          :ok ->
            slots = :ets.new(__MODULE__, [:ordered_set, :private])
            :ets.insert(slots, {:stats, 0, 0, false})
            %__MODULE__{io: io, slots: slots}

          {:error, reason} ->
            :file.close(io)
            failed!(:unlink, reason)
        end

      {:error, reason} ->
        failed!(:open, reason)
    end
  end

  @spec close(t()) :: :ok
  def close(arena) do
    :ets.delete(arena.slots)
    check!(:close, :file.close(arena.io))
  end

  @spec stats(t()) :: map()
  def stats(arena) do
    [{:stats, bytes, live, pinned}] = :ets.lookup(arena.slots, :stats)
    %{bytes: bytes, live_bytes: live, pinned: pinned, cache_bytes: 0}
  end

  @spec put!(t(), binary(), term()) :: row()
  def put!(%{slots: slots} = arena, key, record) when is_binary(key) do
    data = :erlang.term_to_binary({key, record})
    length = byte_size(data)
    size = slot_size(length)
    offset = allocate(slots, size)
    check!(:write, :file.pwrite(arena.io, offset, data))
    :ets.update_counter(slots, :stats, {3, size})
    {offset, length, :erlang.crc32(data)}
  end

  @spec fetch!(t(), binary(), row()) :: term()
  def fetch!(arena, key, {offset, length, crc}) do
    # The length and checksum come from the immutable reference, never the
    # file. Accept exactly one uncompressed ETF pair for the expected key.
    with {:ok, <<131, 104, 2, _::binary>> = data} when byte_size(data) == length <-
           :file.pread(arena.io, offset, length),
         ^crc <- :erlang.crc32(data),
         {{^key, record}, ^length} <- :erlang.binary_to_term(data, [:safe, :used]) do
      record
    else
      {:error, reason} -> failed!(:read, reason)
      _ -> failed!(:read, :invalid_row)
    end
  rescue
    ArgumentError -> failed!(:read, :invalid_row)
  end

  @spec retire(t(), row()) :: :ok
  def retire(%{slots: slots} = arena, {offset, length, _crc}) do
    size = slot_size(length)

    if :ets.lookup_element(slots, :stats, 4) do
      true = :ets.insert_new(slots, {{:retired, offset}, size})
    else
      release(arena, offset, size)
    end

    :ets.update_counter(slots, :stats, {3, -size})
    :ok
  end

  # A checkpoint holds the immutable references captured at its cut. They
  # remain readable until that checkpoint has completed or been cancelled.
  @spec pin(t()) :: :ok
  def pin(arena) do
    false = :ets.lookup_element(arena.slots, :stats, 4)
    :ets.update_element(arena.slots, :stats, {4, true})
    :ok
  end

  @spec unpin(t()) :: :ok
  def unpin(arena) do
    true = :ets.lookup_element(arena.slots, :stats, 4)
    drain(arena)
    :ets.update_element(arena.slots, :stats, {4, false})
    :ok
  end

  defp drain(%{slots: slots} = arena) do
    case :ets.next(slots, {:retired, -1}) do
      {:retired, offset} = key ->
        [{_, size}] = :ets.take(slots, key)
        release(arena, offset, size)
        drain(arena)

      _ ->
        :ok
    end
  end

  # Best fit, rounded to cache lines. The address index coalesces adjacent
  # holes even if their former rows differed in size. Counters include slot
  # padding, but the file only needs writes for the actual payload.
  defp slot_size(length), do: div(length + 63, 64) * 64

  defp allocate(slots, size) do
    case :ets.next(slots, {:size, size, -1}) do
      {:size, available, offset} ->
        remove_hole(slots, offset, available)
        if available > size, do: hole(slots, offset + size, available - size)
        offset

      _ ->
        :ets.update_counter(slots, :stats, {2, size}) - size
    end
  end

  defp release(%{slots: slots} = arena, offset, size) do
    start = merge_left(slots, offset)
    finish = merge_right(slots, offset + size)

    if finish == :ets.lookup_element(slots, :stats, 2) do
      {:ok, ^start} = :file.position(arena.io, start)
      check!(:truncate, :file.truncate(arena.io))
      :ets.update_element(slots, :stats, {2, start})
    else
      hole(slots, start, finish - start)
    end
  end

  defp merge_left(slots, offset) do
    with {:hole, start} <- :ets.prev(slots, {:hole, offset}),
         size when start + size == offset <- :ets.lookup_element(slots, {:hole, start}, 2) do
      remove_hole(slots, start, size)
      start
    else
      _ -> offset
    end
  end

  defp merge_right(slots, offset) do
    case :ets.lookup(slots, {:hole, offset}) do
      [{_, size}] ->
        remove_hole(slots, offset, size)
        offset + size

      [] ->
        offset
    end
  end

  defp hole(slots, offset, size) do
    :ets.insert(slots, [{{:hole, offset}, size}, {{:size, size, offset}}])
  end

  defp remove_hole(slots, offset, size) do
    :ets.delete(slots, {:hole, offset})
    :ets.delete(slots, {:size, size, offset})
  end

  defp check!(_op, :ok), do: :ok
  defp check!(op, {:error, reason}), do: failed!(op, reason)

  defp failed!(op, reason), do: raise("Mirror arena #{op} failed (#{inspect(reason)})")
end
