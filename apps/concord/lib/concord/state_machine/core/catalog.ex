defmodule Concord.StateMachine.Core.Catalog do
  @moduledoc false

  # Two logical tables, one immutable ordered root. A staged mutation always
  # holds ordinary records. Only the adapter may replace them with references
  # to immutable rows, after commit. No resource is opened or modified here.
  alias Concord.KV.Record

  @enforce_keys [:field, :tree, :reader]
  defstruct @enforce_keys ++ [overrides: %{}]

  def pair(tree, reader, overrides) do
    current = %__MODULE__{field: :current, tree: tree, reader: reader}
    {%{current | field: :store, overrides: overrides}, current}
  end

  def install(machine, tree, reader, overrides) do
    {store, current} = pair(tree, reader, overrides)
    %{machine | store: store, current: current, current_keys: tree}
  end

  def put_record(state, key, record) do
    replace_root(state, :gb_trees.enter(key, record, state.current.tree))
  end

  def delete_record(state, key) do
    replace_root(state, :gb_trees.delete_any(key, state.current.tree))
  end

  def replace_root(state, tree) do
    %{
      state
      | current_keys: tree,
        current: %{state.current | tree: tree},
        store: %{state.store | tree: tree}
    }
  end

  # Backup imports may use older value/expiry tuples or raw values. Keep
  # their exact form until a write replaces the row with the normal projection.
  def put_store(%__MODULE__{} = table, key, _stored), do: delete_store(table, key)
  def put_store(table, key, stored), do: Map.put(table, key, stored)

  def delete_store(%__MODULE__{} = table, key),
    do: %{table | overrides: Map.delete(table.overrides, key)}

  def delete_store(table, key), do: Map.delete(table, key)

  def listing_tree(%__MODULE__{tree: tree}), do: tree

  def listing_tree(map) do
    map |> Map.keys() |> Enum.sort() |> Enum.map(&{&1, true}) |> :gb_trees.from_orddict()
  end

  def size(%__MODULE__{tree: tree}), do: :gb_trees.size(tree)
  def size(map), do: map_size(map)
  def keys(%__MODULE__{tree: tree}), do: :gb_trees.keys(tree)
  def keys(map), do: Map.keys(map)
  def has_key?(%__MODULE__{tree: tree}, key), do: :gb_trees.is_defined(key, tree)
  def has_key?(map, key), do: Map.has_key?(map, key)

  def fetch(%__MODULE__{tree: tree} = table, key) do
    case :gb_trees.lookup(key, tree) do
      :none -> :error
      {:value, row} -> {:ok, resolve(table, key, row)}
    end
  end

  def fetch(map, key), do: Map.fetch(map, key)

  def fetch!(table, key) do
    case fetch(table, key) do
      {:ok, value} -> value
      :error -> raise KeyError, key: key
    end
  end

  def get(table, key) do
    case fetch(table, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  def projection(%Record{value: value, expires_at: at}), do: %{value: value, expires_at: at}

  defp resolve(%{field: :current, reader: reader}, key, row), do: record(reader, key, row)

  defp resolve(%{field: :store, overrides: overrides, reader: reader}, key, row) do
    case Map.fetch(overrides, key) do
      {:ok, stored} -> stored
      :error -> projection(record(reader, key, row))
    end
  end

  defp record(_, _, %Record{} = row), do: row
  defp record(reader, key, row), do: reader.(key, row)

  def next(table, iterator) do
    case :gb_trees.next(iterator) do
      :none -> :none
      {key, row, rest} -> {key, resolve(table, key, row), rest}
    end
  end

  def entries(%__MODULE__{tree: tree} = table) do
    Stream.unfold(:gb_trees.iterator(tree), fn cursor ->
      case next(table, cursor) do
        :none -> nil
        {key, value, rest} -> {{key, value}, rest}
      end
    end)
  end

  def entries(map), do: map
  def to_list(%__MODULE__{} = table), do: Enum.to_list(entries(table))
  def to_list(map), do: Map.to_list(map)

  def fold(fun, acc, %__MODULE__{} = table) do
    Enum.reduce(entries(table), acc, fn {key, value}, acc -> fun.(key, value, acc) end)
  end

  def fold(fun, acc, map), do: :maps.fold(fun, acc, map)
end
