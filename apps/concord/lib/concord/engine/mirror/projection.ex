defmodule Concord.Engine.Mirror.Projection do
  @moduledoc false

  alias Concord.Engine.Mirror.Arena
  alias Concord.KV.Record
  alias Concord.StateMachine.Core
  alias Concord.StateMachine.Core.Catalog
  alias ViewstampedReplication.Storage.CheckpointStream.{Builder, Table}

  # Local to a replica incarnation, never part of the configuration hash,
  # protocol, generation manifest or log. Rejoin builds a separate candidate.
  def open(%{catalog_backend: :disk} = config) do
    directory = Path.dirname(Path.expand(config.path))
    if Map.get(config, :bootstrap, false), do: File.mkdir_p!(directory)
    arena = Arena.open!(directory)
    Map.merge(config, %{arena: arena, reader: &Arena.fetch!(arena, &1, &2)})
  end

  def open(%{catalog_backend: :ordered} = config), do: Map.put(config, :reader, make_ref())
  def open(config), do: config

  def close(%{arena: arena}), do: Arena.close(arena)
  def close(_), do: :ok
  def pin(%{arena: arena}), do: Arena.pin(arena)
  def pin(_), do: :ok
  def unpin(%{arena: arena}), do: Arena.unpin(arena)
  def unpin(_), do: :ok

  def stats(config, machine) do
    stats = if arena = config[:arena], do: Arena.stats(arena), else: %{}

    Map.merge(stats, %{
      backend: Map.get(config, :catalog_backend, :maps),
      rows: Catalog.size(machine.current)
    })
  end

  def restore(config, nil), do: {:ok, convert(config, Core.init())}

  def restore(%{reader: reader}, %{
        state_machine:
          %{
            state: %{
              current: %Catalog{reader: reader},
              store: %Catalog{reader: reader}
            }
          } = snapshot
      }),
      do: restore_validated(snapshot)

  def restore(config, %{state_machine: snapshot}) do
    with {:ok, machine} <- Core.restore(snapshot), do: {:ok, convert(config, machine)}
  end

  # Only the freshly validated roots are eligible. Never import a persisted
  # cache or trust a plain backup. Admission still checks root identity.
  defp restore_validated(snapshot) do
    with {:ok, machine} <- Core.restore_catalog(snapshot) do
      if map_size(machine.leases) == 0 and map_size(machine.indexes) == 0 do
        stats = Map.put(machine.statistics, :checked_projection, {machine.store, machine.current})
        {:ok, %{machine | statistics: stats}}
      else
        {:ok, machine}
      end
    end
  end

  # Normal writes only visit keys in Core's change set. A bulk import can
  # replace both maps, including historical representations of store rows.
  defp convert(%{reader: reader} = config, %{representation: :current} = machine) do
    {tree, overrides} =
      :maps.fold(
        fn key, record, {tree, overrides} ->
          stored = Map.fetch!(machine.store, key)
          {insert(tree, config, key, record), remember(overrides, key, stored, record)}
        end,
        {:gb_trees.empty(), %{}},
        machine.current
      )

    Catalog.install(machine, tree, reader, overrides)
  end

  defp convert(_, machine), do: machine

  defp remember(overrides, key, stored, record) do
    if stored === Catalog.projection(record), do: overrides, else: Map.put(overrides, key, stored)
  end

  defp insert(tree, config, key, record) do
    # Don't retain a sub-binary into an entire checkpoint row or WAL batch.
    key = :binary.copy(key)
    row = if arena = config[:arena], do: Arena.put!(arena, key, record), else: record
    :gb_trees.enter(key, row, tree)
  end

  def commit(%{reader: _} = config, previous, %{current: %Catalog{}} = machine, changes) do
    if arena = config[:arena] do
      tree = persist(arena, previous.current.tree, machine.current.tree, changes)
      machine |> Catalog.replace_root(tree) |> refresh_projection()
    else
      machine
    end
  end

  def commit(%{reader: _} = config, previous, machine, _changes) do
    next = convert(config, machine)

    if config[:arena] && match?(%Catalog{}, previous.current) do
      fold_rows(previous.current.tree, :ok, fn _, ref, _ -> Arena.retire(config.arena, ref) end)
    end

    next
  end

  def commit(_config, _previous, machine, _changes), do: machine

  # Core checked these immutable logical roots. On disk the same rows have
  # just acquired immutable references. Don't keep staged records reachable.
  defp refresh_projection(%{statistics: %{checked_projection: _} = stats} = machine) do
    %{machine | statistics: %{stats | checked_projection: {machine.store, machine.current}}}
  end

  defp refresh_projection(machine), do: machine

  defp persist(_arena, tree, tree, :all), do: tree

  defp persist(arena, previous, tree, :all) do
    fold_rows(previous, :ok, fn key, ref, _ ->
      if :gb_trees.lookup(key, tree) != {:value, ref}, do: Arena.retire(arena, ref)
    end)

    fold_rows(tree, tree, fn
      key, %Record{} = row, acc -> insert(acc, %{arena: arena}, key, row)
      _, _, acc -> acc
    end)
  end

  defp persist(arena, previous, tree, changes) do
    Enum.reduce(changes, tree, fn
      {:current, key}, tree ->
        old = :gb_trees.lookup(key, previous)
        new = :gb_trees.lookup(key, tree)
        replace(arena, key, old, new, tree)

      _, tree ->
        tree
    end)
  end

  defp replace(_, _, same, same, tree), do: tree

  defp replace(arena, key, old, new, tree) do
    if match?({:value, _}, old), do: Arena.retire(arena, elem(old, 1))

    case new do
      :none -> tree
      {:value, %Record{} = row} -> insert(tree, %{arena: arena}, key, row)
    end
  end

  defp fold_rows(tree, acc, fun), do: fold_next(:gb_trees.iterator(tree), acc, fun)

  defp fold_next(cursor, acc, fun) do
    case :gb_trees.next(cursor) do
      :none -> acc
      {key, row, rest} -> fold_next(rest, fun.(key, row, acc), fun)
    end
  end

  # The VSR writer sees two normal row sources. Neither the local reader
  # nor an arena reference appears in the serialized v4 state.
  def snapshot(%{current: %Catalog{reader: reader}} = machine) do
    case Core.stream_snapshot(machine, &wire/2) do
      # An error while reading a *serving* local projection is fatal. Rebuild
      # from verified storage instead of retrying a possibly damaged row.
      {:error, {:invalid_snapshot, :invalid_state}} when is_function(reader) ->
        exit(:mirror_invalid_disk_projection)

      result ->
        result
    end
  end

  def snapshot(machine), do: Core.snapshot(machine)

  # Installation has already validated the complete candidate during restore.
  def wire(snapshot), do: wire(snapshot, nil)

  defp wire(%{state: %{current: %Catalog{} = current, store: store} = state} = snapshot, check) do
    %{snapshot | state: %{state | current: table(current, check), store: table(store, nil)}}
  end

  defp wire(snapshot, _), do: snapshot

  defp table(table, check) do
    Table.new(Catalog.size(table), :gb_trees.iterator(table.tree), &next(table, check, &1))
  end

  defp next(table, nil, cursor), do: Catalog.next(table, cursor)

  defp next(table, check, cursor) do
    case Catalog.next(table, cursor) do
      :none -> :none
      {key, row, _} = item -> if check.(key, row) == :ok, do: item, else: :invalid
    end
  end

  def builder(config), do: %Builder{start: &start(config, &1, &2, &3)}

  defp start(config, :current, _, %{representation: :current}) do
    put = fn
      tree, key, %Record{value: _, expires_at: _} = record when is_binary(key) and key != "" ->
        if :gb_trees.is_defined(key, tree),
          do: :error,
          else: {:ok, insert(tree, config, key, record)}

      _, _, _ ->
        :error
    end

    finish = fn tree ->
      {_, current} = Catalog.pair(tree, config.reader, %{})
      {:ok, current}
    end

    {:ok, :gb_trees.empty(), put, finish}
  end

  defp start(%{reader: reader}, :store, count, %{
         representation: :current,
         current: %Catalog{reader: reader, tree: tree} = current
       }) do
    if count == Catalog.size(current) do
      finish = fn {_progress, overrides} ->
        {store, _} = Catalog.pair(tree, reader, overrides)
        {:ok, store}
      end

      progress = {:ordered, :gb_trees.iterator(tree)}
      {:ok, {progress, %{}}, &accept_store(current, &1, &2, &3), finish}
    else
      :error
    end
  end

  defp start(_, :store, _, %{representation: :current}), do: :error
  defp start(_, _, _, _), do: :default

  # The ordered writer emits both tables in lockstep. Verify each key while
  # walking the existing root, without allocating another index. On older
  # map-ordered streams the first gap bounds the remaining keys from below.
  defp accept_store(current, {{:ordered, cursor}, overrides}, key, stored) when is_binary(key) do
    case Catalog.next(current, cursor) do
      {^key, record, rest} ->
        {:ok, {{:ordered, rest}, remember(overrides, key, stored, record)}}

      {expected, _, _} when key > expected ->
        accept_store(current, {{:unordered, expected, %{}}, overrides}, key, stored)

      _ ->
        :error
    end
  end

  # Every key below the gap was already matched. Check only the unordered
  # suffix for duplicates. Equal counts plus unique membership prove coverage.
  defp accept_store(current, {{:unordered, lower, seen}, overrides}, key, stored)
       when is_binary(key) and key >= lower and not is_map_key(seen, key) do
    case Catalog.fetch(current, key) do
      {:ok, record} ->
        progress = {:unordered, lower, Map.put(seen, :binary.copy(key), true)}
        {:ok, {progress, remember(overrides, key, stored, record)}}

      :error ->
        :error
    end
  end

  defp accept_store(_, _, _, _), do: :error
end
