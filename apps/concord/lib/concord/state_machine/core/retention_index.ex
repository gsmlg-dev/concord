defmodule Concord.StateMachine.Core.RetentionIndex do
  @moduledoc false

  alias Concord.StateMachine.Core.Catalog

  # Rebuildable, in-process indexes. The queue stores one candidate per key
  # ordered by the first compact_revision at which it can be discarded.
  # Always remove oldest first, so a tombstone is never removed before all
  # the preceding live rows that it hides.
  def attach(%{statistics: %{retention: _}} = machine), do: machine

  def attach(machine) do
    garbage =
      machine.history_keys
      |> :gb_trees.iterator()
      |> build_garbage(machine, :gb_trees.empty())

    expires =
      Catalog.fold(
        fn
          key, %{expires_at: at}, tree when is_integer(at) ->
            :gb_trees.enter({at, key}, true, tree)

          _, _, tree ->
            tree
        end,
        :gb_trees.empty(),
        machine.current
      )

    requests =
      :maps.fold(
        fn key, entry, tree ->
          :gb_trees.enter({entry.revision, entry.cached_at, key}, true, tree)
        end,
        :gb_trees.empty(),
        machine.requests
      )

    install(machine, %{
      garbage: garbage,
      expires: expires,
      requests: requests,
      history_bytes: :erlang.external_size(machine.history),
      requests_bytes: :erlang.external_size(machine.requests)
    })
  end

  defp build_garbage(iterator, machine, queue) do
    case :gb_trees.next(iterator) do
      :none ->
        queue

      {key, _, rest} ->
        build_garbage(rest, machine, put_candidate(queue, candidate(machine, key)))
    end
  end

  defp install(machine, index),
    do: %{machine | statistics: Map.put(machine.statistics, :retention, index)}

  # Bulk restore and reconciliation rebuild all statistics from scratch.
  def refresh(previous, %{statistics: %{retention: index}} = machine, changes) do
    index =
      Enum.reduce(changes, index, fn
        {:history, {key, _revision} = row}, acc ->
          bytes =
            acc.history_bytes + row_size(machine.history, row) - row_size(previous.history, row)

          %{acc | history_bytes: bytes, garbage: requeue(acc.garbage, previous, machine, key)}

        {:current, key}, acc ->
          expires =
            update_expiry(
              acc.expires,
              key,
              Catalog.get(previous.current, key),
              Catalog.get(machine.current, key)
            )

          %{acc | expires: expires, garbage: requeue(acc.garbage, previous, machine, key)}

        _, acc ->
          acc
      end)

    install(machine, index)
  end

  def refresh(_previous, machine, _changes), do: attach(machine)

  defp update_expiry(tree, key, %{expires_at: at}, next) when is_integer(at),
    do: update_expiry(:gb_trees.delete_any({at, key}, tree), key, nil, next)

  defp update_expiry(tree, key, _previous, %{expires_at: at}) when is_integer(at),
    do: :gb_trees.enter({at, key}, true, tree)

  defp update_expiry(tree, _key, _previous, _next), do: tree

  defp requeue(queue, previous, machine, key) do
    queue =
      case candidate(previous, key) do
        nil -> queue
        {at, _} -> :gb_trees.delete_any({at, key}, queue)
      end

    put_candidate(queue, candidate(machine, key))
  end

  defp put_candidate(queue, nil), do: queue

  defp put_candidate(queue, {at, {key, _} = row}),
    do: :gb_trees.enter({at, key}, row, queue)

  # history_keys stores negative revisions, with the oldest at the right.
  # A live record is the boundary anchor until its successor enters the
  # compacted range. The last live record may be followed by current.
  defp candidate(machine, key) do
    case :gb_trees.lookup(key, machine.history_keys) do
      :none ->
        nil

      {:value, revisions} ->
        {negative, _, newer} = :gb_trees.take_largest(revisions)
        row = {key, -negative}
        record = Map.fetch!(machine.history, row)

        cond do
          record.version == 0 -> {-negative, row}
          not :gb_trees.is_empty(newer) -> {-elem(:gb_trees.largest(newer), 0), row}
          current = Catalog.get(machine.current, key) -> {current.mod_revision, row}
          true -> nil
        end
    end
  end

  def next(machine) do
    case :gb_trees.next(:gb_trees.iterator(machine.statistics.retention.garbage)) do
      {{at, _key}, row, _} when at <= machine.compact_revision -> row
      _ -> :none
    end
  end

  def cleanup_due?(machine, now_seconds) do
    case :gb_trees.next(:gb_trees.iterator(machine.statistics.retention.expires)) do
      {{at, _key}, _, _} -> now_seconds > at
      :none -> false
    end
  end

  # Exactly the frozen cache eviction order {revision, cached_at, key}.
  # Only new receipts reach this code. A cache hit cannot move its expiry.
  def cache_request(machine, key, entry, minimum_revision, max_count) do
    index = machine.statistics.retention
    order = :gb_trees.enter({entry.revision, entry.cached_at, key}, true, index.requests)
    requests = Map.put(machine.requests, key, entry)
    bytes = index.requests_bytes + row_size(requests, key)

    {requests, order, bytes} = retire(requests, order, bytes, minimum_revision, max_count)
    install(%{machine | requests: requests}, %{index | requests: order, requests_bytes: bytes})
  end

  defp retire(requests, order, bytes, minimum_revision, max_count) do
    case :gb_trees.next(:gb_trees.iterator(order)) do
      {{revision, _, key} = oldest, _, _}
      when revision < minimum_revision or map_size(requests) > max_count ->
        retire(
          Map.delete(requests, key),
          :gb_trees.delete(oldest, order),
          bytes - row_size(requests, key),
          minimum_revision,
          max_count
        )

      _ ->
        {requests, order, bytes}
    end
  end

  # ETF maps omit the version byte of both a key and its value.
  defp row_size(rows, key) do
    case Map.fetch(rows, key) do
      {:ok, entry} -> :erlang.external_size(key) + :erlang.external_size(entry) - 2
      :error -> 0
    end
  end
end
