defmodule Concord.MirrorBuilderTest do
  use ExUnit.Case, async: true

  alias Concord.Engine.Mirror.Projection
  alias Concord.KV.Record
  alias Concord.StateMachine.Core
  alias Concord.StateMachine.Core.Catalog
  alias ViewstampedReplication.Storage.Generation

  @moduletag :tmp_dir
  @keys ["a", "b", "c", "d"]

  # Old v1 streams used map iteration. Construct valid frames so tests can
  # force a given key order or a duplicate independently of the running OTP.
  defp frame(term) do
    body = :erlang.term_to_binary(term, [:deterministic])
    len = byte_size(body)
    <<len::32, :erlang.crc32(<<len::32>>)::32, :erlang.crc32(body)::32, body::binary>>
  end

  defp decode(config, keys, overrides \\ %{}, current_keys \\ @keys) do
    {:ok, snapshot} = Core.snapshot(%{Core.init() | revision: 1, command_count: 1})
    {empty, scalars} = Enum.split_with(:maps.to_list(snapshot.state), fn {_, v} -> is_map(v) end)
    extra = for {field, _} <- empty, field not in [:current, :store], do: {field, 0}
    fields = [current: length(current_keys), store: length(keys)] ++ extra
    logical = %{state_machine: %{snapshot | state: Map.new(scalars)}, last_op_number: 1}
    header = frame({:vsr_checkpoint_rows_v1, logical, fields})
    current = for key <- current_keys, do: frame({key, Record.next(1, 1, nil, nil)})

    store =
      for key <- keys do
        frame({key, Map.get(overrides, key, %{value: 1, expires_at: nil})})
      end

    File.write!(config.path, [header, current, store])
    Generation.read_stream(config.path, 1024 * 1024, Projection.builder(config))
  end

  test "an external catalog cannot supply the local reader", %{tmp_dir: dir} do
    config = Projection.open(%{catalog_backend: :ordered, path: Path.join(dir, "stream")})
    forged = Catalog.install(Core.init(), :gb_trees.empty(), nil, %{})
    {:ok, snapshot} = Core.snapshot(forged)
    decoded = :erlang.binary_to_term(:erlang.term_to_binary(snapshot))
    assert {:error, :invalid_snapshot} = Projection.restore(config, %{state_machine: decoded})
  end

  test "row validation is mandatory before an ordered checkpoint can publish", %{tmp_dir: dir} do
    config = Projection.open(%{catalog_backend: :disk, path: Path.join(dir, "stream")})
    {:ok, decoded} = decode(config, @keys)
    {:ok, machine} = Projection.restore(config, decoded)
    bad = Catalog.put_record(machine, "d", Record.next(1, 2, nil, nil))
    assert {:error, _} = Core.snapshot(bad)
    assert {:ok, staged} = Projection.snapshot(bad)

    assert {:error, :invalid_snapshot} =
             Generation.write_stream(Path.join(dir, "rejected"), %{
               decoded
               | state_machine: staged
             })

    :ok = Projection.close(config)
  end

  for backend <- [:ordered, :disk] do
    @tag backend: backend
    test "#{backend} accepts ordered and map-ordered rows and preserves raw values", context do
      config =
        Projection.open(%{
          catalog_backend: context.backend,
          path: Path.join(context.tmp_dir, "stream")
        })

      try do
        for keys <- [@keys, ~w(a b d c), ~w(d c b a)] do
          assert {:ok, decoded} = decode(config, keys, %{"a" => 1, "c" => 1})
          assert {:ok, machine} = Projection.restore(config, decoded)
          assert Catalog.keys(machine.current) == @keys
          assert machine.store.overrides === %{"a" => 1, "c" => 1}
          assert :erts_debug.same(machine.current.tree, machine.store.tree)
          assert :erts_debug.same(machine.current.tree, machine.current_keys)

          {:ok, snapshot} = Core.snapshot(machine)
          logical = %{decoded | state_machine: Projection.wire(snapshot)}
          path = config.path <> "-" <> Enum.join(keys)
          assert {:ok, _, _} = Generation.write_stream(path, logical)
          assert {:ok, ordinary} = Generation.read_stream(path)
          assert {:ok, plain} = Core.restore(ordinary.state_machine)
          assert plain.store === Map.new(Catalog.entries(machine.store))
          assert plain.current === Map.new(Catalog.entries(machine.current))
        end
      after
        Projection.close(config)
      end
    end
  end

  test "duplicates on either side of the first gap, unknown and missing keys fail", %{
    tmp_dir: dir
  } do
    config = Projection.open(%{catalog_backend: :ordered, path: Path.join(dir, "stream")})
    assert {:error, :invalid_checkpoint_stream} = decode(config, @keys, %{}, ~w(a b b d))

    for keys <- [~w(a a c d), ~w(a c a d), ~w(a c c d), ~w(a c b b), ~w(a b c e), ~w(a b c)] do
      assert {:error, :invalid_checkpoint_stream} = decode(config, keys)
    end
  end

  test "ordered and fallback paths retain exact mismatches for strict validation", %{tmp_dir: dir} do
    config = Projection.open(%{catalog_backend: :ordered, path: Path.join(dir, "stream")})

    for keys <- [@keys, ~w(a d b c)],
        bad <- [%{value: 1.0, expires_at: nil}, %{value: 1, expires_at: 2}] do
      assert {:ok, decoded} = decode(config, keys, %{"b" => bad})
      assert Catalog.fetch!(decoded.state_machine.state.store, "b") === bad

      assert {:error, {:invalid_snapshot, {:store_current_mismatch, "b"}}} =
               Projection.restore(config, decoded)
    end
  end
end
