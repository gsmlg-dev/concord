defmodule Concord.Sync.CheckedChangesTest do
  use ExUnit.Case, async: false

  alias Concord.Sync
  alias Concord.Sync.{Dispatcher, Event}

  setup do
    start_supervised!(Dispatcher)
    previous = Application.get_env(:concord, :change_log_max_entries)

    on_exit(fn ->
      if previous do
        Application.put_env(:concord, :change_log_max_entries, previous)
      else
        Application.delete_env(:concord, :change_log_max_entries)
      end
    end)

    :ok
  end

  test "a page never advances past a partial transaction or a different engine" do
    assert :ok = Dispatcher.reset(10)
    assert {:ok, start} = Sync.event_cursor()
    first = event(11, 0)
    second = event(12, 0)
    third = event(12, 1)
    local = %{event(20, 0) | id: {:local, 20, 0}}
    Dispatcher.dispatch([first])
    Dispatcher.dispatch([second, third])
    Dispatcher.dispatch([local])
    assert {:ok, [^first], cursor} = Sync.checked_changes(start, limit: 2)
    assert cursor.revision == 11
    assert {:error, :revision_exceeds_limit} = Sync.checked_changes(cursor, limit: 1)
    assert {:ok, [^second, ^third], last} = Sync.checked_changes(cursor, limit: 2)
    assert last.revision == 12
    assert {:ok, [], ^last} = Sync.checked_changes(last)
    assert [^local] = Sync.changes(20, 20)
    assert {:error, :invalid_cursor} = Sync.checked_changes(%{last | revision: 13})
  end

  test "automatic eviction drops complete revisions and identifies gaps even when empty" do
    Application.put_env(:concord, :change_log_max_entries, 2)
    assert {:ok, start} = Sync.event_cursor()
    Dispatcher.dispatch([event(1, 0), event(1, 1), event(1, 2)])
    assert {:error, {:compacted, 1}} = Sync.checked_changes(start)
    assert [] == Sync.changes(1, 1)
    assert {:ok, current} = Sync.event_cursor()
    assert {:ok, [], ^current} = Sync.checked_changes(current)
  end

  test "manual compaction and epoch changes signal the correct recovery path" do
    assert {:ok, start} = Sync.event_cursor()
    Dispatcher.dispatch([event(1, 0), event(1, 1)])
    assert 2 == Sync.compact(2)
    assert {:error, {:compacted, 1}} = Sync.checked_changes(start)
    assert {:ok, current} = Sync.event_cursor()
    Dispatcher.dispatch([event(2, 0)])
    local = %{event(3, 0) | id: {:local, 3, 0}}
    Dispatcher.dispatch([local])
    assert :ok = Dispatcher.reset(7)
    assert {:error, :resync_required} = Sync.checked_changes(current)
    assert {:ok, %{revision: 7} = installed} = Sync.event_cursor()
    assert {:ok, [], ^installed} = Sync.checked_changes(installed)
    assert [^local] = Sync.changes(0, 100)
    stop_supervised!(Dispatcher)
    assert {:error, :sync_unavailable} = Sync.checked_changes(installed)
    start_supervised!(Dispatcher)
    assert {:error, :resync_required} = Sync.checked_changes(installed)
  end

  defp event(revision, index) do
    %Event{
      id: {{:mirror, :test}, revision, index},
      revision: revision,
      key: Integer.to_string(index),
      type: :put
    }
  end
end
