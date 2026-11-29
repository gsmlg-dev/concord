defmodule Concord.MirrorJournalTest do
  use ExUnit.Case, async: true

  alias Concord.Engine.Mirror.Journal

  @moduletag :tmp_dir

  test "a restart preserves an unacknowledged prepare without making it visible", %{tmp_dir: path} do
    config = config(path)
    assert {:ok, journal} = Journal.open(config)
    initial = Journal.head(journal)
    entry = Journal.entry(journal, config.local, 10, {:put, "key", "value"})

    assert {:ok, _journal} = Journal.prepare(journal, entry)
    assert {:ok, restarted} = Journal.open(%{config | bootstrap: false})
    assert {:ok, ^entry} = Journal.prepared(restarted)
    assert Journal.head(restarted) == initial
    assert :error = Journal.fetch(restarted, 1)

    assert {:ok, committed} = Journal.commit(restarted, entry)
    assert {:ok, ^entry} = Journal.fetch(committed, 1)
    assert {:ok, reopened} = Journal.open(%{config | bootstrap: false})
    assert Journal.head(reopened) == Journal.head(committed)
    assert :error = Journal.prepared(reopened)
  end

  test "a peer's committed prefix can replace local prepare, but a fork is rejected", %{
    tmp_dir: root
  } do
    config = config(Path.join(root, "local"))
    peer = %{config | local: :two, path: Path.join(root, "peer")}
    assert {:ok, local} = Journal.open(config)
    assert {:ok, other} = Journal.open(peer)

    uncommitted = Journal.entry(local, config.local, 10, {:put, "key", "pending"})
    selected = Journal.entry(other, peer.local, 10, {:put, "key", "acknowledged"})
    assert {:ok, local} = Journal.prepare(local, uncommitted)
    assert {:error, :mirror_prepared_conflict} = Journal.prepare(local, selected)

    assert {:ok, local} = Journal.discard_prepared(local)
    assert {:ok, local} = Journal.prepare(local, selected)
    assert {:ok, local} = Journal.commit(local, selected)
    assert {:ok, ^selected} = Journal.fetch(local, 1)

    assert {:ok, distinct} = Journal.prepare(other, uncommitted)
    assert {:ok, distinct} = Journal.commit(distinct, uncommitted)
    forked = Journal.entry(distinct, peer.local, 11, {:delete, "key"})
    assert {:error, :mirror_divergent_history} = Journal.prepare(local, forked)
  end

  test "the journal is bound to its original identity and command format", %{tmp_dir: path} do
    config = config(path)
    assert {:error, :mirror_bootstrap_required} = Journal.open(%{config | bootstrap: false})
    assert {:ok, journal} = Journal.open(config)
    entry = Journal.entry(journal, config.local, 10, {:put, "key", "value"})
    assert {:concord_command, 1, 10, _} = entry.operation

    assert {:error, :mirror_identity_mismatch} = Journal.open(%{config | command_version: 2})
    assert {:error, :mirror_identity_mismatch} = Journal.open(%{config | group: "other"})
    assert {:error, :mirror_identity_mismatch} = Journal.open(%{config | local: :two})
  end

  defp config(path) do
    %{
      path: path,
      group: "test-mirror",
      local: :one,
      primary: :one,
      members: [:one, :two],
      command_version: 1,
      bootstrap: true
    }
  end
end
