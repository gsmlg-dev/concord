defmodule ViewstampedReplication.Storage.CheckpointStream do
  @moduledoc false

  defmodule Table do
    @moduledoc false
    @enforce_keys [:size, :cursor, :next, :token]
    defstruct @enforce_keys

    # A local, frozen row source. next/1 returns :none or {key, value, cursor}
    # in strictly increasing order, allowing duplicate checks in constant space.
    # A decoded map with a :__struct__ key must never supply executable code.
    def new(size, cursor, next) when is_integer(size) and size >= 0 and is_function(next, 1) do
      token = Process.get(__MODULE__) || make_ref()
      Process.put(__MODULE__, token)
      %__MODULE__{size: size, cursor: cursor, next: next, token: token}
    end

    def local?(%__MODULE__{token: token}),
      do: is_reference(token) and token == Process.get(__MODULE__)
  end

  defmodule Builder do
    @moduledoc false
    # start.(field, count, earlier_fields) returns :default, :error or
    # {:ok, acc, put, finish}. A custom put.(acc, key, value) owns the
    # duplicate-key check and returns {:ok, acc} or :error. finish.(acc)
    # validates the complete field and returns {:ok, table} or :error.
    @enforce_keys [:start]
    defstruct @enforce_keys
  end

  # This is the logical transfer format. The opaque snapshot metadata stays
  # together, while the state machine's tables are streamed one row at a time.
  # Local WAL positions, replica identity, pending entries and hard state live
  # only in the local manifest. No second machine is sent to an encoder process.
  @max_row 256 * 1024 * 1024
  @block 1024 * 1024
  @format :vsr_checkpoint_rows_v1

  def write(path, snapshot, limit) do
    with {:ok, writer} <- start(path, snapshot, limit), do: drain(writer)
  end

  defp drain(writer) do
    case step(writer, 256) do
      {:more, writer} -> drain(writer)
      result -> result
    end
  end

  def start(path, %{state_machine: %{state: state}} = snapshot, limit) when is_map(state) do
    with {:ok, fields, iterators} <- tables(state),
         {:ok, io} <-
           :file.open(String.to_charlist(path), [
             :binary,
             :raw,
             :write,
             :exclusive,
             :delayed_write
           ]) do
      scalars = Map.drop(state, Enum.map(fields, &elem(&1, 0)))
      header = {@format, put_in(snapshot.state_machine.state, scalars), fields}
      writer = {io, limit, 0, :crypto.hash_init(:sha256)}

      case put_record(writer, header) do
        {:ok, writer} ->
          {:ok, {writer, iterators}}

        error ->
          :file.close(io)
          error
      end
    end
  end

  def start(_path, _snapshot, _limit), do: {:error, :invalid_snapshot}

  defp tables(state) do
    state
    |> :maps.to_list()
    |> Enum.filter(fn {_, value} -> is_map(value) end)
    |> Enum.sort(:desc)
    |> Enum.reduce_while({:ok, [], []}, &add_table/2)
  end

  defp add_table(
         {field, %Table{size: size, cursor: cursor, next: next, token: token} = table},
         {:ok, fields, iterators}
       )
       when map_size(table) == 5 and is_reference(token) and is_function(next, 1) do
    if Table.local?(table) and is_integer(size) and size >= 0 do
      iterator = {:ordered, size, cursor, next, :first}
      {:cont, {:ok, [{field, size} | fields], [iterator | iterators]}}
    else
      {:halt, {:error, :invalid_snapshot}}
    end
  end

  defp add_table({field, map}, {:ok, fields, iterators}) do
    {:cont, {:ok, [{field, map_size(map)} | fields], [:maps.iterator(map) | iterators]}}
  end

  def cancel({{io, _, _, _}, _}), do: :file.close(io)

  def step({{_, _, bytes, _}, _} = cursor, max_rows) when max_rows > 0 do
    advance(cursor, max_rows, bytes + @block)
  end

  defp advance({{io, _, bytes, hash}, []}, _, _) do
    result = :file.sync(io)

    with :ok <- :file.close(io),
         :ok <- result do
      {:ok, bytes, :crypto.hash_final(hash)}
    end
  end

  defp advance({{_, _, bytes, _}, _} = cursor, remaining, stop)
       when remaining == 0 or bytes >= stop,
       do: {:more, cursor}

  defp advance({writer, [iterator | rest]} = cursor, remaining, stop) do
    case next_row(iterator) do
      :none ->
        advance({writer, rest}, remaining, stop)

      :invalid ->
        cancel(cursor)
        {:error, :invalid_snapshot}

      {key, value, next} ->
        case put_record(writer, {key, value}) do
          {:ok, writer} ->
            advance({writer, [next | rest]}, remaining - 1, stop)

          error ->
            cancel(cursor)
            error
        end
    end
  end

  defp next_row({:ordered, remaining, cursor, next, previous}) do
    case next.(cursor) do
      :none when remaining == 0 ->
        :none

      {key, value, cursor} when remaining > 0 and (previous == :first or previous < {key}) ->
        {key, value, {:ordered, remaining - 1, cursor, next, {key}}}

      _ ->
        :invalid
    end
  end

  defp next_row(iterator), do: :maps.next(iterator)

  defp put_record({io, limit, bytes, hash}, record) do
    size = :erlang.external_size(record, [:deterministic])

    if size > @max_row or size + 12 + bytes > limit do
      {:error, :checkpoint_capacity}
    else
      body = :erlang.term_to_binary(record, [:deterministic])
      len = byte_size(body)
      header = <<len::32, :erlang.crc32(<<len::32>>)::32, :erlang.crc32(body)::32>>

      with :ok <- write_frame(io, header, body) do
        {:ok, {io, limit, bytes + 12 + len, :crypto.hash_update(hash, [header, body])}}
      end
    end
  end

  defp write_frame(io, header, body) when byte_size(body) + 12 <= @block,
    do: :file.write(io, [header, body])

  defp write_frame(io, header, body) do
    with :ok <- :file.write(io, header), do: put_blocks(io, body)
  end

  defp put_blocks(io, <<part::binary-size(@block), rest::binary>>) do
    with :ok <- :file.write(io, part), do: put_blocks(io, rest)
  end

  defp put_blocks(_, <<>>), do: :ok
  defp put_blocks(io, part), do: :file.write(io, part)

  # An optional in-process callback can propose a value from an earlier
  # field for sharing. A local Builder can instead consume validated rows
  # directly into an application-specific representation.
  def read(path, limit, options, share \\ nil) do
    with {:ok, %{type: :regular, size: size}} when size <= limit <- File.lstat(path),
         {:ok, io} <- :file.open(String.to_charlist(path), [:read, :raw, :binary, :read_ahead]) do
      try do
        decode(io, size, options, share)
      after
        :file.close(io)
      end
    else
      {:ok, _} -> {:error, :checkpoint_capacity}
      error -> error
    end
  end

  defp decode(io, size, options, share) do
    reader = {io, size, options}

    with {:ok, {@format, %{state_machine: %{state: scalars}} = snapshot, fields}, reader}
         when is_map(scalars) and is_list(fields) <- next_record(reader),
         false <- Enum.any?(:maps.to_list(scalars), fn {_, value} -> is_map(value) end),
         {:ok, state, {_, 0, _}} <- read_fields(reader, fields, scalars, share) do
      {:ok, put_in(snapshot.state_machine.state, state)}
    else
      _ -> {:error, :invalid_checkpoint_stream}
    end
  end

  defp read_fields(reader, [], state, _share), do: {:ok, state, reader}

  defp read_fields(reader, [{field, count} | fields], state, share)
       when is_atom(field) and not is_map_key(state, field) and is_integer(count) and count >= 0 do
    with {:ok, acc, put, finish} <- builder(share, field, count, state),
         {:ok, acc, reader} <- read_rows(reader, count, acc, put),
         {:ok, rows} <- finish.(acc) do
      read_fields(reader, fields, Map.put(state, field, rows), share)
    else
      _ -> :invalid
    end
  end

  defp read_fields(_, _, _, _), do: :invalid

  defp builder(%Builder{start: start}, field, count, state) do
    case start.(field, count, state) do
      :default -> builder(nil, field, count, state)
      {:ok, _, put, finish} = spec when is_function(put, 3) and is_function(finish, 1) -> spec
      _ -> :invalid
    end
  end

  defp builder(nil, _, _, _), do: {:ok, %{}, &insert/3, &{:ok, &1}}

  defp builder(share, field, _, state) when is_function(share, 3) do
    put = fn rows, key, value ->
      candidate = share.(field, state, key)
      insert(rows, key, if(candidate === value, do: candidate, else: value))
    end

    {:ok, %{}, put, &{:ok, &1}}
  end

  defp insert(rows, key, value) when not is_map_key(rows, key),
    do: {:ok, Map.put(rows, key, value)}

  defp insert(_, _, _), do: :error

  defp read_rows(reader, 0, rows, _put), do: {:ok, rows, reader}

  defp read_rows(reader, count, rows, put) do
    with {:ok, {key, value}, reader} <- next_record(reader),
         {:ok, rows} <- put.(rows, key, value) do
      read_rows(reader, count - 1, rows, put)
    else
      _ -> :invalid
    end
  end

  defp next_record({io, remaining, options}) do
    with {:ok, <<size::32, header_crc::32, crc::32>>} <- :file.read(io, 12),
         true <- size <= @max_row and size + 12 <= remaining,
         true <- :erlang.crc32(<<size::32>>) == header_crc,
         {:ok, payload} when byte_size(payload) == size <- :file.read(io, size),
         false <- match?(<<131, 80, _::binary>>, payload),
         true <- :erlang.crc32(payload) == crc,
         {term, ^size} <- :erlang.binary_to_term(payload, [:used | options]) do
      {:ok, term, {io, remaining - 12 - size, options}}
    else
      _ -> :invalid
    end
  rescue
    ArgumentError -> :invalid
  end

  def verify(path, bytes, digest) do
    with {:ok, verifier} <- start_verify(path, bytes, digest) do
      verify_blocks(verifier)
    end
  end

  def start_verify(path, bytes, digest) do
    with {:ok, %{size: ^bytes, type: :regular}} <- File.lstat(path),
         {:ok, io} <- :file.open(String.to_charlist(path), [:read, :raw, :binary]) do
      {:ok, {io, :crypto.hash_init(:sha256), digest}}
    else
      {:ok, _} -> {:error, :invalid_checkpoint_size}
      error -> error
    end
  end

  def cancel_verify({io, _, _}), do: :file.close(io)

  def step_verify({io, hash, digest}) do
    case :file.read(io, @block) do
      {:ok, data} ->
        {:more, {io, :crypto.hash_update(hash, data), digest}}

      :eof ->
        with :ok <- :file.close(io) do
          if :crypto.hash_final(hash) == digest, do: :ok, else: {:error, :checkpoint_checksum}
        end

      error ->
        :file.close(io)
        error
    end
  end

  defp verify_blocks(verifier) do
    case step_verify(verifier) do
      {:more, next} -> verify_blocks(next)
      result -> result
    end
  end
end
