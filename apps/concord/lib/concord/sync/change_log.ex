defmodule Concord.Sync.ChangeLog do
  @moduledoc """
  ETS-backed bounded change log for Concord.

  Stores `%Event{}` records keyed by `{revision, op_index}` in an
  `:ordered_set` ETS table. Supports range queries for historical replay
  and automatic compaction to bound memory usage.
  """

  alias Concord.Sync.{Dispatcher, Event}

  @table :concord_change_log
  @default_max_entries 100_000

  @doc """
  Ensures the change log ETS table exists.
  """
  def ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [:ordered_set, :named_table, :public])

      _table ->
        :ok
    end
  end

  @doc """
  Appends events to the change log. Called from the state machine
  on every mutation.
  """
  @spec append([Event.t()]) :: :ok
  def append(events) when is_list(events) do
    events
    |> Enum.with_index()
    |> Enum.each(fn {%Event{} = event, index} ->
      :ets.insert(@table, {event_key(event, index), event})
    end)

    maybe_compact()
    :ok
  end

  @doc false
  @spec append_new([Event.t()]) :: [Event.t()]
  def append_new(events) when is_list(events) do
    {inserted, _dropped} = append_batch(events)
    inserted
  end

  @doc false
  def append_batch(events) do
    inserted =
      events
      |> Enum.with_index()
      |> Enum.reduce([], fn {%Event{} = event, index}, acc ->
        if :ets.insert_new(@table, {event_key(event, index), event}),
          do: [event | acc],
          else: acc
      end)
      |> Enum.reverse()

    {inserted, maybe_compact()}
  end

  @doc false
  def clear_mirror do
    :ets.select_delete(@table, [{{{:_, {{:mirror, :_}, :_, :_}}, :_}, [], [true]}])
  end

  @doc false
  def mirror_page(after_revision, high, limit) do
    # The table is ordered by {revision, id}. Start immediately before the
    # first possible Mirror event and read one extra row to detect a split.
    page({after_revision + 1, 0}, high, limit, [])
  end

  defp page(key, high, remaining, acc) do
    case :ets.next_lookup(@table, key) do
      :"$end_of_table" ->
        {:ok, Enum.reverse(acc), high}

      {{revision, _}, _} when revision > high.revision ->
        {:ok, Enum.reverse(acc), high}

      {{revision, {{:mirror, _}, _, _}}, _} when remaining == 0 ->
        completed_page(acc, revision, high)

      {{_, {{:mirror, _}, _, _}} = next, [{_, event}]} ->
        page(next, high, remaining - 1, [event | acc])

      {next, _} ->
        page(next, high, remaining, acc)
    end
  end

  defp completed_page(acc, following_revision, high) do
    case Enum.drop_while(acc, &(&1.revision == following_revision)) do
      [] -> {:error, :revision_exceeds_limit}
      [last | _] = events -> {:ok, Enum.reverse(events), %{high | revision: last.revision}}
    end
  end

  @doc """
  Returns events in the revision range `[from, to]` (inclusive).
  """
  @spec changes(non_neg_integer(), non_neg_integer(), keyword()) :: [Event.t()]
  def changes(from_revision, to_revision, opts \\ []) do
    limit = Keyword.get(opts, :limit, 1000)

    match_spec = [
      {{{:"$1", :"$2"}, :"$3"}, [{:>=, :"$1", from_revision}, {:"=<", :"$1", to_revision}],
       [:"$3"]}
    ]

    case :ets.whereis(@table) do
      :undefined ->
        []

      _ ->
        :ets.select(@table, match_spec)
        |> Enum.sort_by(&{&1.revision, &1.id})
        |> Enum.take(limit)
    end
  end

  @doc """
  Returns the earliest revision still in the change log, or `0` if empty.
  """
  @spec earliest_revision() :: non_neg_integer()
  def earliest_revision do
    case :ets.whereis(@table) do
      :undefined ->
        0

      _ ->
        case :ets.first(@table) do
          :"$end_of_table" -> 0
          {rev, _} -> rev
        end
    end
  end

  @doc """
  Compacts the change log to keep only entries after `keep_revision`.
  """
  @spec compact(non_neg_integer()) :: non_neg_integer()
  def compact(keep_revision) when is_integer(keep_revision) and keep_revision >= 0 do
    case Process.whereis(Dispatcher) do
      server when is_pid(server) and server != self() ->
        GenServer.call(server, {:compact, keep_revision})

      _ ->
        compact_local(keep_revision)
    end
  end

  defp compact_local(keep_revision) do
    case :ets.whereis(@table) do
      :undefined ->
        0

      _ ->
        match_spec = [
          {{{:"$1", :"$2"}, :_}, [{:<, :"$1", keep_revision}], [true]}
        ]

        :ets.select_delete(@table, match_spec)
    end
  end

  # Never leave half a transaction in the cache. A single revision larger
  # than the configured cap is evicted in full and creates a detectable gap.
  defp maybe_compact do
    max = Application.get_env(:concord, :change_log_max_entries, @default_max_entries)
    size = :ets.info(@table, :size)

    if size > max, do: evict(size - div(max * 4, 5), nil, 0), else: 0
  end

  defp evict(remaining, boundary, dropped) do
    case :ets.first(@table) do
      {revision, id} = key when remaining > 0 or revision == boundary ->
        :ets.delete(@table, key)
        dropped = if match?({{:mirror, _}, _, _}, id), do: revision, else: dropped
        evict(remaining - 1, revision, dropped)

      _ ->
        dropped
    end
  end

  defp event_key(%Event{revision: revision, id: nil}, index),
    do: {revision, {:legacy, index}}

  defp event_key(%Event{revision: revision, id: id}, _index), do: {revision, id}
end
