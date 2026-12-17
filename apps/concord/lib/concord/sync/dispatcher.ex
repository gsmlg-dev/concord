defmodule Concord.Sync.Dispatcher do
  @moduledoc """
  Receives committed change events and forwards them to the Watch Hub and
  Change Log.
  """

  use GenServer
  alias Concord.Sync.{ChangeLog, Event, WatchHub}

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Dispatch events directly (called from state machine or tests).
  """
  @spec dispatch([Event.t()]) :: :ok
  def dispatch(events) when is_list(events) do
    GenServer.cast(__MODULE__, {:dispatch, events})
  end

  @doc false
  def reset(revision) when is_integer(revision) and revision >= 0 do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      server -> GenServer.call(server, {:reset_mirror, revision})
    end
  end

  @doc false
  def event_cursor, do: checked_call(:event_cursor)

  @doc false
  def checked_changes(cursor, limit), do: checked_call({:checked_changes, cursor, limit})

  defp checked_call(message) do
    GenServer.call(__MODULE__, message)
  catch
    :exit, _ -> {:error, :sync_unavailable}
  end

  # ──────────────────────────────────────────────
  # GenServer callbacks
  # ──────────────────────────────────────────────

  @impl true
  def init(_opts) do
    ChangeLog.ensure_table()
    {:ok, %{events_dispatched: 0, cursor: new_cursor(0), floor: 0}}
  end

  # These calls share the writer's mailbox, so an event batch and its
  # corresponding eviction watermark are always observed together.
  @impl true
  def handle_call({:reset_mirror, revision}, _from, state) do
    ChangeLog.clear_mirror()
    {:reply, :ok, %{state | cursor: new_cursor(revision), floor: revision}}
  end

  def handle_call(:event_cursor, _from, state), do: {:reply, {:ok, state.cursor}, state}

  def handle_call({:checked_changes, cursor, limit}, _from, state),
    do: {:reply, read_page(state, cursor, limit), state}

  def handle_call({:compact, keep}, _from, state) do
    deleted = ChangeLog.compact(keep)
    floor = max(state.floor, min(keep - 1, state.cursor.revision))
    {:reply, deleted, %{state | floor: floor}}
  end

  @impl true
  def handle_cast({:dispatch, events}, state) do
    {events, dropped} = ChangeLog.append_batch(events)
    WatchHub.notify(events)

    :telemetry.execute(
      [:concord, :sync, :event_dispatched],
      %{count: length(events)},
      %{node: node()}
    )

    revision = Enum.reduce(events, state.cursor.revision, &mirror_revision/2)

    {:noreply,
     %{
       state
       | events_dispatched: state.events_dispatched + length(events),
         cursor: %{state.cursor | revision: revision},
         floor: max(state.floor, dropped)
     }}
  end

  @impl true
  def handle_info({:changes, events}, state) when is_list(events) do
    handle_cast({:dispatch, events}, state)
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  defp new_cursor(revision), do: %{epoch: :crypto.strong_rand_bytes(16), revision: revision}

  defp mirror_revision(%Event{id: {{:mirror, _}, _, _}, revision: revision}, high),
    do: max(high, revision)

  defp mirror_revision(_event, high), do: high

  defp read_page(state, %{epoch: epoch, revision: revision}, limit)
       when is_binary(epoch) and is_integer(revision) and revision >= 0 and limit in 1..10_000 do
    cond do
      epoch != state.cursor.epoch -> {:error, :resync_required}
      revision < state.floor -> {:error, {:compacted, state.floor}}
      revision > state.cursor.revision -> {:error, :invalid_cursor}
      true -> ChangeLog.mirror_page(revision, state.cursor, limit)
    end
  end

  defp read_page(_state, _cursor, _limit), do: {:error, :invalid_cursor}
end
