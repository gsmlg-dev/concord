defmodule Concord.MirrorArenaTest do
  use ExUnit.Case, async: true

  alias Concord.Engine.Mirror.Arena
  alias Concord.KV.Record

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{arena: Arena.open!(dir)}
  end

  test "binary keys and complete records round-trip without a named file or live-row ETS index",
       %{arena: arena, tmp_dir: dir} do
    for i <- 1..100 do
      key = <<0, 255, i>>

      record =
        Record.next(%{seq: i, data: <<255, 0>>}, i, nil, i + 100, %{
          lease: 9,
          metadata: %{value: nil}
        })

      ref = Arena.put!(arena, key, record)
      assert record === Arena.fetch!(arena, key, ref)
      assert_raise RuntimeError, ~r/invalid_row/, fn -> Arena.fetch!(arena, "wrong", ref) end
    end

    assert File.ls!(dir) == []
    assert :ets.info(arena.slots, :size) == 1
    assert %{bytes: bytes, live_bytes: bytes, cache_bytes: 0, pinned: false} = Arena.stats(arena)
    assert bytes > 0
    assert :ok = Arena.close(arena)
    assert :undefined == :ets.info(arena.slots)
  end

  test "a pinned cut can read overwritten and deleted rows until release", %{arena: arena} do
    old = Arena.put!(arena, "k", 1)
    deleted = Arena.put!(arena, "x", 2)
    :ok = Arena.pin(arena)
    :ok = Arena.retire(arena, old)
    :ok = Arena.retire(arena, deleted)
    current = Arena.put!(arena, "k", 3)

    assert 1 == Arena.fetch!(arena, "k", old)
    assert 2 == Arena.fetch!(arena, "x", deleted)
    assert 3 == Arena.fetch!(arena, "k", current)
    assert %{bytes: 192, live_bytes: 64, pinned: true} = Arena.stats(arena)

    :ok = Arena.unpin(arena)
    replacement = Arena.put!(arena, "k", 4)
    assert elem(replacement, 0) == elem(old, 0)
    assert_raise RuntimeError, ~r/invalid_row/, fn -> Arena.fetch!(arena, "k", old) end
    assert 3 == Arena.fetch!(arena, "k", current)
    assert 4 == Arena.fetch!(arena, "k", replacement)
    assert %{bytes: 192, live_bytes: 128, pinned: false} = Arena.stats(arena)
  end

  test "holes coalesce on both sides, split on reuse and truncate at the tail", %{arena: arena} do
    [a, b, c, d, e] = for n <- 1..5, do: Arena.put!(arena, "k", n)
    for ref <- [b, d, c], do: Arena.retire(arena, ref)

    large = Arena.put!(arena, "large", :binary.copy("!", 96))
    small = Arena.put!(arena, "small", nil)
    assert elem(large, 0) == elem(b, 0)
    assert elem(small, 0) == elem(d, 0)
    assert nil == Arena.fetch!(arena, "small", small)
    assert %{bytes: 320, live_bytes: 320} = Arena.stats(arena)

    for ref <- [a, small, large, e], do: Arena.retire(arena, ref)
    assert %{bytes: 0, live_bytes: 0} = Arena.stats(arena)
    assert {:ok, 0} = :file.position(arena.io, :eof)
    assert :ets.info(arena.slots, :size) == 1
  end

  test "mixed-size replacements preserve all live rows across repeated cuts", %{arena: arena} do
    live =
      Enum.reduce(1..20, %{}, fn cut, rows ->
        Arena.pin(arena)
        next = replace_rows(arena, rows, cut)
        check_rows(arena, rows)
        Arena.unpin(arena)
        check_rows(arena, next)
        next
      end)

    for {_key, {ref, _value}} <- live, do: Arena.retire(arena, ref)
    assert %{bytes: 0, live_bytes: 0} = Arena.stats(arena)
  end

  test "a changed byte, trailing bytes and a short read fail closed", %{arena: arena} do
    {offset, size, _crc} = ref = Arena.put!(arena, "key", "value")
    :ok = :file.pwrite(arena.io, offset + size - 1, "z")
    assert_raise RuntimeError, ~r/invalid_row/, fn -> Arena.fetch!(arena, "key", ref) end

    data = :erlang.term_to_binary({"key", "value"}) <> <<0>>
    :ok = :file.pwrite(arena.io, offset, data)
    trailing = {offset, byte_size(data), :erlang.crc32(data)}
    assert_raise RuntimeError, ~r/invalid_row/, fn -> Arena.fetch!(arena, "key", trailing) end

    {:ok, _} = :file.position(arena.io, offset + size - 1)
    :ok = :file.truncate(arena.io)
    assert_raise RuntimeError, ~r/invalid_row/, fn -> Arena.fetch!(arena, "key", ref) end
  end

  test "a dead owner leaves no named files or tables to trust on restart", %{tmp_dir: dir} do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        arena = Arena.open!(dir)
        Arena.put!(arena, "k", :private)
        send(parent, {:ready, self(), arena})
        Process.sleep(:infinity)
      end)

    assert_receive {:ready, ^pid, arena}, 1_000
    assert_raise ArgumentError, fn -> Arena.put!(arena, "k", :other_writer) end
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 1_000
    assert :undefined == :ets.info(arena.slots)
    assert File.ls!(dir) == []
    assert %{bytes: 0, live_bytes: 0} = Arena.stats(Arena.open!(dir))
  end

  test "open and write failures stop the caller", %{arena: arena, tmp_dir: dir} do
    assert_raise RuntimeError, ~r/open failed/, fn -> Arena.open!(Path.join(dir, "missing")) end
    :ok = :file.close(arena.io)
    assert_raise RuntimeError, ~r/write failed/, fn -> Arena.put!(arena, "k", :data) end
  end

  defp replace_rows(arena, rows, cut) do
    Map.new(1..100, fn n ->
      key = <<n>>
      value = :binary.copy(<<cut>>, rem(397 * n * cut, 2048))
      ref = Arena.put!(arena, key, value)
      if old = rows[key], do: Arena.retire(arena, elem(old, 0))
      {key, {ref, value}}
    end)
  end

  defp check_rows(arena, rows) do
    for {key, {ref, value}} <- rows do
      assert value === Arena.fetch!(arena, key, ref)
    end
  end
end
