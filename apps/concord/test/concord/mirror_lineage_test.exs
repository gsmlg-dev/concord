defmodule Concord.MirrorLineageTest do
  use ExUnit.Case, async: true

  alias Concord.Engine.Mirror.{Journal, Lineage, Transfer}

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    config = %{
      path: root,
      group: "lineage",
      members: [:one, :two],
      local: :one,
      primary: :one,
      bootstrap: true,
      checkpoint: true,
      checkpoint_max_bytes: 8_192,
      command_version: 1
    }

    {:ok, journal} = Journal.open(config)

    state = %{
      journal: journal,
      config: config,
      armed: true,
      paired_head: nil,
      artifact_epoch: 0,
      transfer: nil
    }

    %{state: state, head: Journal.head(journal)}
  end

  test "ready alone cannot authorize truncation and activation can resume after a crash", %{
    state: state,
    head: head
  } do
    assert {:reply, {:error, :mirror_checkpoint_not_negotiated}, _} =
             Lineage.handle({:active, head}, state)

    assert {:reply, :ok, ready} = Lineage.handle({:ready, head}, state)
    refute ready.armed
    refute Lineage.active?(ready.journal.lineage)
    refute Lineage.proves?(ready.journal.lineage, head)
    assert {:ok, journal} = Journal.open(%{state.config | bootstrap: false})
    assert {:reply, :ok, active} = Lineage.handle({:active, head}, %{state | journal: journal})
    assert Lineage.proves?(active.journal.lineage, head)
    refute Lineage.compatible?(Lineage.info(active), %{})

    assert {:error, :mirror_checkpoint_required} =
             Journal.open(%{state.config | checkpoint: false})
  end

  test "a paired prepare and a lost commit ACK have distinct proofs after restart", %{
    state: state,
    head: old
  } do
    active = activate(state, old)
    entry = Journal.entry(active.journal, :one, 20, {:put, "key", "original"}, :paired)
    cursor = Lineage.entry_cursor(entry)
    {:ok, pending} = Journal.prepare(active.journal, entry)
    {:reply, :ok, _} = Lineage.handle({:sending, old, cursor}, %{active | journal: pending})

    {:ok, after_prepare} = Journal.open(%{state.config | bootstrap: false})
    assert Lineage.proves?(after_prepare.lineage, old)
    refute Lineage.proves?(after_prepare.lineage, cursor)

    assert {:reply, {:error, :mirror_divergent_history}, _} =
             Lineage.handle({:committed, cursor}, %{active | journal: after_prepare})

    assert {:ok, _} = Journal.commit(after_prepare, entry)
    {:ok, lost_ack} = Journal.open(%{state.config | bootstrap: false})
    assert Lineage.proves?(lost_ack.lineage, old)
    assert Lineage.proves?(lost_ack.lineage, cursor)
    {index, digest, _} = cursor
    refute Lineage.proves?(lost_ack.lineage, {index, digest, :two})
    refute Lineage.proves?(lost_ack.lineage, {index, :crypto.strong_rand_bytes(32), :one})
    {:reply, :ok, _} = Lineage.handle({:committed, cursor}, %{active | journal: lost_ack})
    {:ok, confirmed} = Journal.open(%{state.config | bootstrap: false})
    assert Lineage.rolled_back?(confirmed.lineage, old)
    refute Lineage.rolled_back?(confirmed.lineage, cursor)
    refute Lineage.proves?(confirmed.lineage, old)
    assert Lineage.proves?(confirmed.lineage, cursor)
  end

  test "a replaced prepare can never authorize snapshot overwrite", %{state: state, head: head} do
    active = activate(state, head)
    entry = Journal.entry(active.journal, :one, 30, {:put, "key", "discarded"}, :paired)
    cursor = Lineage.entry_cursor(entry)
    {:ok, prepared} = Journal.prepare(active.journal, entry)

    {:reply, :ok, tracked} =
      Lineage.handle({:sending, head, cursor}, %{active | journal: prepared})

    {:ok, discarded} = Journal.discard_prepared(tracked.journal)
    winner = Journal.entry(discarded, :one, 40, {:put, "key", "winner"})
    {:ok, prepared} = Journal.prepare(discarded, winner)
    {:ok, _} = Journal.commit(prepared, winner)
    {:ok, reopened} = Journal.open(%{state.config | bootstrap: false})
    assert Journal.head(reopened) == Lineage.entry_cursor(winner)
    refute Lineage.proves?(reopened.lineage, cursor)
    assert Lineage.proves?(reopened.lineage, head)
  end

  test "a transfer is session scoped, bounded, resumable and fails closed on digest mismatch",
       %{state: state, head: head} do
    active = activate(state, head)

    offer = %{
      format: 1,
      cursor: {7, :crypto.strong_rand_bytes(32), :one},
      identity: active.journal.identity,
      previous: head,
      source_session: :crypto.strong_rand_bytes(16),
      bytes: 3,
      digest: :crypto.hash(:sha256, "abc")
    }

    for invalid <- [
          %{offer | bytes: 8_193},
          %{offer | identity: <<0>>},
          %{offer | previous: offer.cursor}
        ] do
      assert {:reply, {:error, :mirror_invalid_transfer}, ^active} =
               Transfer.handle({:begin, invalid}, active)
    end

    {:reply, {:ok, 0}, started} = Transfer.handle({:begin, offer}, active)
    refute started.armed
    {:reply, {:ok, 3}, staged} = Transfer.handle({:chunk, offer, 0, "abd"}, started)
    assert {:reply, {:ok, 3}, ^staged} = Transfer.handle({:begin, offer}, staged)

    assert {:reply, {:error, :mirror_invalid_checkpoint}, failed} =
             Transfer.handle({:install, offer}, staged)

    assert failed.journal == active.journal
    refute failed.armed
    assert failed.transfer == nil
    refute File.exists?(Path.join(state.config.path, "mirror-transfer.recv.tmp"))
  end

  test "a transfer can restart with a fresh donor and expires when abandoned", %{
    state: state,
    head: head
  } do
    active = activate(state, head)

    offer = %{
      format: 1,
      cursor: {3, :crypto.strong_rand_bytes(32), :one},
      identity: active.journal.identity,
      previous: head,
      source_session: :crypto.strong_rand_bytes(16),
      bytes: 3,
      digest: :crypto.hash(:sha256, "abc")
    }

    {:reply, {:ok, 0}, first} = Transfer.handle({:begin, offer}, active)
    {:reply, {:ok, 3}, first} = Transfer.handle({:chunk, offer, 0, "abc"}, first)
    newer = %{offer | source_session: :crypto.strong_rand_bytes(16)}
    {:reply, {:ok, 0}, second} = Transfer.handle({:begin, newer}, first)
    assert {:noreply, ^second} = Transfer.expire(first.transfer.timer, second)

    assert {:reply, {:error, :mirror_stale_transfer}, ^second} =
             Transfer.handle({:install, offer}, second)

    stale = put_in(second.transfer.touched_at, System.monotonic_time(:millisecond) - 60_000)
    {:noreply, expired} = Transfer.expire(stale.transfer.timer, stale)
    assert expired.transfer == nil
    refute expired.armed
    refute File.exists?(Path.join(state.config.path, "mirror-transfer.recv.tmp"))
    assert expired.journal == active.journal
  end

  defp activate(state, head) do
    {:reply, :ok, ready} = Lineage.handle({:ready, head}, state)
    {:reply, :ok, active} = Lineage.handle({:active, head}, ready)
    active
  end
end
