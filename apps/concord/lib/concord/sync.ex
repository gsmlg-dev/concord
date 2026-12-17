defmodule Concord.Sync do
  @moduledoc """
  Public API for Concord's sync and watch protocol.

  ## Pull model — `changes/3`

      events = Concord.Sync.changes(1840, 1850)

  ## Push model — `watch/2`

      {:ok, ref} = Concord.Sync.watch({:prefix, "/tasks/"}, self())

      receive do
        {:concord_event, ^ref, %Event{}} -> ...
      end

      :ok = Concord.Sync.unwatch(ref)

  ## Stream wrapper — `watch_stream/2`

      Concord.Sync.watch_stream({:prefix, "/tasks/"})
      |> Stream.each(&IO.inspect/1)
      |> Stream.run()
  """

  alias Concord.KV.Selector
  alias Concord.Sync.{ChangeLog, Dispatcher, Event, WatchHub}

  @type event_cursor :: %{epoch: binary(), revision: non_neg_integer()}

  @doc """
  Returns the position of the local Mirror event dispatcher.

  Capture this cursor before taking a fresh application snapshot. Events
  dispatched during snapshot construction may overlap the snapshot and can
  be deduplicated by revision. The cursor identifies a local event stream,
  independent of the MVCC history window and the current committed op.
  """
  @spec event_cursor() :: {:ok, event_cursor()} | {:error, :sync_unavailable}
  defdelegate event_cursor(), to: Dispatcher

  @doc """
  Reads complete Mirror revisions after a local event cursor.

  Use the returned cursor to poll again. A dispatcher or Mirror restart, or
  installation of a peer snapshot, invalidates the old epoch. On
  `:resync_required` or `{:compacted, floor}`, rebuild from a fresh snapshot.
  A revision that cannot fit in the page returns `:revision_exceeds_limit`.
  Increase `:limit` (1..10,000, default 1,000) or resync from a snapshot.
  """
  @spec checked_changes(event_cursor(), keyword()) ::
          {:ok, [Event.t()], event_cursor()}
          | {:error,
             :invalid_cursor
             | :sync_unavailable
             | :resync_required
             | :revision_exceeds_limit
             | {:compacted, non_neg_integer()}}
  def checked_changes(cursor, opts \\ []) do
    Dispatcher.checked_changes(cursor, Keyword.get(opts, :limit, 1_000))
  end

  @doc """
  Returns events in the revision range `[from, to]` (inclusive).

  ## Options

  - `:limit` — max events to return (default: 1000)
  """
  @spec changes(non_neg_integer(), non_neg_integer(), keyword()) :: [Event.t()]
  def changes(from_revision, to_revision, opts \\ []) do
    ChangeLog.changes(from_revision, to_revision, opts)
  end

  @doc """
  Subscribes the given process to events matching the selector.

  Returns `{:ok, watch_ref}`.

  ## Options

  - `:max_queue` — max pending events before backpressure (default: 1000)
  """
  @spec watch(Selector.t(), pid(), keyword()) :: {:ok, reference()} | {:error, term()}
  def watch(selector, subscriber_pid \\ self(), opts \\ []) do
    WatchHub.subscribe(selector, subscriber_pid, opts)
  end

  @doc """
  Unsubscribes a watch by its reference.
  """
  @spec unwatch(reference()) :: :ok
  def unwatch(watch_ref) do
    WatchHub.unsubscribe(watch_ref)
  end

  @doc """
  Returns a `Stream` that yields events matching the selector.

  The stream blocks on `receive` and yields one event at a time.
  Terminates when the calling process receives `:concord_watch_done`.
  """
  @spec watch_stream(Selector.t(), keyword()) :: Enumerable.t()
  def watch_stream(selector, opts \\ []) do
    Stream.resource(
      fn ->
        {:ok, ref} = watch(selector, self(), opts)
        ref
      end,
      fn ref ->
        receive do
          {:concord_event, ^ref, event} ->
            {[event], ref}

          {:concord_slow_consumer, ^ref} ->
            {[:slow_consumer], ref}

          :concord_watch_done ->
            {:halt, ref}
        end
      end,
      fn ref ->
        unwatch(ref)
      end
    )
  end

  @doc """
  Returns the earliest revision still in the change log.
  """
  @spec earliest_revision() :: non_neg_integer()
  def earliest_revision do
    ChangeLog.earliest_revision()
  end

  @doc """
  Compacts the change log, removing entries before `keep_revision`.
  """
  @spec compact(non_neg_integer()) :: non_neg_integer()
  def compact(keep_revision) do
    ChangeLog.compact(keep_revision)
  end

  @doc """
  Returns the number of active watchers.
  """
  @spec watcher_count() :: non_neg_integer()
  def watcher_count do
    WatchHub.count()
  end
end
