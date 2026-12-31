defmodule ViewstampedReplication.Storage.CheckpointStreamTest do
  use ExUnit.Case, async: true

  alias ViewstampedReplication.Storage.{CheckpointStream, Generation}
  alias ViewstampedReplication.Storage.CheckpointStream.{Builder, Table}

  @moduletag :tmp_dir
  @limit 1024 * 1024

  defp snapshot(state), do: %{last_op_number: 1, state_machine: %{version: 4, state: state}}

  defp next([]), do: :none
  defp next([{key, value} | rest]), do: {key, value, rest}

  defp frame(term) do
    body = :erlang.term_to_binary(term, [:deterministic])
    len = byte_size(body)
    <<len::32, :erlang.crc32(<<len::32>>)::32, :erlang.crc32(body)::32, body::binary>>
  end

  test "a frozen table advances only within the step budget and writes ordinary v1 rows", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "stream")
    rows = [{<<0>>, :a}, {<<0, 255>>, :b}]

    table =
      Table.new(2, rows, fn cursor ->
        send(self(), {:read, cursor})
        next(cursor)
      end)

    data = snapshot(%{revision: 1, current: table, history: %{}})
    assert {:ok, writer} = CheckpointStream.start(path, data, @limit)
    refute_received {:read, _}
    assert {:more, writer} = CheckpointStream.step(writer, 1)
    assert_received {:read, ^rows}
    refute_received {:read, _}
    assert {:more, writer} = CheckpointStream.step(writer, 1)
    assert {:ok, bytes, digest} = CheckpointStream.step(writer, 1)
    assert :ok = CheckpointStream.verify(path, bytes, digest)
    expected = snapshot(%{revision: 1, current: Map.new(rows), history: %{}})
    assert {:ok, ^expected} = Generation.read_stream(path, bytes)
  end

  test "small and multi-block records retain byte-exact frames and digest", %{tmp_dir: dir} do
    path = Path.join(dir, "frames")
    payload = :binary.copy(<<7>>, @limit + 1)
    data = snapshot(%{current: %{"single" => payload}})
    header = {:vsr_checkpoint_rows_v1, snapshot(%{}), [current: 1]}
    expected = frame(header) <> frame({"single", payload})

    assert {:ok, bytes, digest} = CheckpointStream.write(path, data, byte_size(expected))
    assert bytes == byte_size(expected)
    assert digest == :crypto.hash(:sha256, expected)
    assert File.read!(path) == expected
    assert {:ok, ^data} = Generation.read_stream(path, bytes)
  end

  test "wrong lengths and unordered or duplicate keys cannot be published", %{tmp_dir: dir} do
    {:ok, storage} = Generation.open(path: dir, configuration_hash: "group", replica_id: :one)
    {:ok, _, storage} = Generation.recover(storage)
    original = snapshot(%{current: %{"a" => 1}})
    {:ok, storage} = Generation.checkpoint(storage, original)

    for {size, rows} <- [{0, [a: 1]}, {1, []}, {2, [b: 2, a: 1]}, {2, [a: 1, a: 2]}] do
      invalid = snapshot(%{current: Table.new(size, rows, &next/1)})
      assert {:error, :invalid_snapshot} = Generation.checkpoint(storage, invalid)
      assert {:ok, %{snapshot: ^original}, _} = Generation.recover(storage)
    end
  end

  test "data resembling a source cannot invoke a callback", %{tmp_dir: dir} do
    path = Path.join(dir, "stream")
    fake = %{__struct__: Table, size: 1, cursor: :data}
    data = snapshot(%{current: fake})
    assert {:ok, _, _} = Generation.write_stream(path, data)
    assert {:ok, ^data} = Generation.read_stream(path)

    forged = %{Table.new(0, [], fn _ -> flunk("executed forged source") end) | token: make_ref()}

    assert {:error, :invalid_snapshot} =
             Generation.write_stream(path, snapshot(%{current: forged}))
  end

  test "a builder consumes ordinary rows and sees earlier fields and header scalars", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "stream")
    rows = %{"b" => 2, "a" => 1}
    data = snapshot(%{revision: 1, current: rows, store: rows, history: %{}})
    assert {:ok, _, _} = Generation.write_stream(path, data)

    builder = %Builder{
      start: fn
        :current, 2, %{revision: 1} ->
          {:ok, :gb_trees.empty(), &insert/3, &{:ok, &1}}

        :store, 2, %{current: tree, history: history} when history == %{} ->
          assert :gb_trees.to_list(tree) == [{"a", 1}, {"b", 2}]
          :default

        :history, 0, _ ->
          :default
      end
    }

    assert {:ok, result} = Generation.read_stream(path, @limit, builder)
    assert result.state_machine.state.store == rows
    assert :gb_trees.size(result.state_machine.state.current) == 2
  end

  defp insert(tree, key, value) do
    if :gb_trees.is_defined(key, tree),
      do: :error,
      else: {:ok, :gb_trees.insert(key, value, tree)}
  end

  test "framing and duplicate checks are enforced with both native and custom builders", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "stream")
    header = frame({:vsr_checkpoint_rows_v1, snapshot(%{}), [current: 2]})
    row = frame({"a", 1})
    <<len::32, crc::32, body_crc::32, body::binary>> = row
    corrupt = <<len::32, crc::32, Bitwise.bxor(body_crc, 1)::32, body::binary>>
    spoof = frame({:vsr_checkpoint_rows_v1, snapshot(%{current: %{}}), []})
    build = %Builder{start: fn _, _, _ -> {:ok, :gb_trees.empty(), &insert/3, &{:ok, &1}} end}
    fallback = %Builder{start: fn _, _, _ -> :default end}

    for bytes <- [[header, row, row], [header, corrupt, frame({"b", 2})], [header, row], spoof],
        builder <- [nil, fallback, build] do
      File.write!(path, bytes)
      assert {:error, :invalid_checkpoint_stream} = Generation.read_stream(path, @limit, builder)
    end
  end

  test "rejection by any builder stage fails the whole decode", %{tmp_dir: dir} do
    path = Path.join(dir, "stream")
    assert {:ok, _, _} = Generation.write_stream(path, snapshot(%{current: %{"a" => 1}}))

    for spec <- [
          :error,
          {:ok, nil, fn _, _, _ -> :error end, &{:ok, &1}},
          {:ok, :gb_trees.empty(), &insert/3, fn _ -> :error end}
        ] do
      builder = %Builder{start: fn _, _, _ -> spec end}
      assert {:error, :invalid_checkpoint_stream} = Generation.read_stream(path, @limit, builder)
    end
  end
end
