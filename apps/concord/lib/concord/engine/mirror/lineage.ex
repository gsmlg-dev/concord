defmodule Concord.Engine.Mirror.Lineage do
  @moduledoc false

  alias Concord.Engine.Mirror.Journal

  # Only committed cursors on our own chain may witness ancestry after truncation.
  # A proposed K+1 is evidence of an ambiguity, never proof of a committed write.
  def active?(%{phase: :active}), do: true
  def active?(_lineage), do: false

  def info(%{journal: journal, config: config} = state) do
    pending = Journal.prepared(journal)

    paired_origin =
      case pending do
        {:ok, %{metadata: %{mode: :paired}, client_id: origin}} -> origin
        _ -> nil
      end

    %{
      checkpoint_protocol: if(Map.get(config, :checkpoint, false), do: 1, else: 0),
      lineage: canonical(journal),
      base: journal.log.base_op_number,
      pending?: pending != :error,
      paired_origin: paired_origin,
      sending?: match?(%{role: :sending}, state.transfer)
    }
  end

  def valid?(nil, _members, _committed), do: true

  def valid?(
        %{phase: phase, confirmed: confirmed, candidate: candidate} = lineage,
        members,
        committed
      )
      when phase in [:ready, :active] and map_size(lineage) == 3 do
    valid_cursor?(confirmed, members, committed) and
      valid_candidate?(candidate, members, committed, elem(confirmed, 0), phase)
  end

  def valid?(_lineage, _members, _committed), do: false

  defp valid_candidate?(nil, _members, _committed, _index, _phase), do: true

  defp valid_candidate?({kind, cursor}, members, committed, index, :active)
       when kind in [:tentative, :canonical] do
    limit = if kind == :tentative, do: committed + 1, else: committed
    valid_cursor?(cursor, members, limit) and elem(cursor, 0) > index
  end

  defp valid_candidate?(_candidate, _members, _committed, _index, _phase), do: false

  defp valid_cursor?({index, digest, owner}, members, max) do
    is_integer(index) and index >= 0 and index <= max and
      is_binary(digest) and byte_size(digest) == 32 and owner in members
  end

  defp valid_cursor?(_cursor, _members, _max), do: false

  def installed(cursor), do: %{phase: :active, confirmed: cursor, candidate: nil}

  # Run against the untrimmed log before every checkpoint. If a prepare was
  # discarded and replaced, only the digest of the entry actually committed wins.
  def canonical(
        %{lineage: %{candidate: {:tentative, {index, _, _} = cursor}} = lineage} = journal
      )
      when index <= journal.committed do
    confirmed? = index >= journal.log.base_op_number and Journal.cursor(journal, index) == cursor
    %{lineage | candidate: if(confirmed?, do: {:canonical, cursor})}
  end

  def canonical(journal), do: journal.lineage

  def proves?(%{phase: :active, confirmed: cursor}, cursor), do: true
  def proves?(%{phase: :active, candidate: {:canonical, cursor}}, cursor), do: true
  def proves?(_lineage, _cursor), do: false

  def ancestor?(journal, {index, _, _} = cursor) do
    if index < journal.log.base_op_number do
      proves?(canonical(journal), cursor)
    else
      Journal.cursor(journal, index) == cursor
    end
  end

  # An old backup may still have a valid digest within the retained WAL.
  # Once the peer has confirmed a later commit, that backup needs manual repair.
  def rolled_back?(%{phase: :active, confirmed: {minimum, _, _}}, {index, _, _}),
    do: index < minimum

  def rolled_back?(_lineage, _cursor), do: false

  def compatible?(local, remote) do
    cond do
      is_nil(local[:lineage]) and is_nil(remote[:lineage]) -> true
      local[:checkpoint_protocol] != 1 or remote[:checkpoint_protocol] != 1 -> false
      active?(local[:lineage]) and is_nil(remote[:lineage]) -> false
      active?(remote[:lineage]) and is_nil(local[:lineage]) -> false
      true -> true
    end
  end

  def paired?(%{local: local, remote: remote}) when not is_nil(remote),
    do: active?(local[:lineage]) and active?(remote[:lineage])

  def paired?(_route), do: false

  def handle(_action, %{config: %{checkpoint: false}} = state),
    do: {:reply, {:error, :mirror_checkpoint_disabled}, state}

  def handle({phase, head}, %{journal: journal} = state)
      when phase in [:ready, :active, :observed] do
    cond do
      Journal.head(journal) != head ->
        reject(state, :mirror_head_changed)

      Journal.prepared(journal) != :error ->
        reject(state, :mirror_prepared_conflict)

      active?(journal.lineage) and phase == :observed ->
        persist(state, installed(head))

      active?(journal.lineage) ->
        {:reply, :ok, state}

      phase == :ready ->
        # Neither side may continue alone midway through the first handshake.
        persist(%{state | armed: false, paired_head: nil}, %{installed(head) | phase: :ready})

      phase == :active and match?(%{phase: :ready, confirmed: ^head}, journal.lineage) ->
        persist(state, installed(head))

      true ->
        reject(state, :mirror_checkpoint_not_negotiated)
    end
  end

  def handle({:sending, previous, target}, %{journal: journal} = state) do
    with true <- active?(journal.lineage),
         true <- valid_cursor?(previous, journal.members, journal.committed),
         true <- valid_cursor?(target, journal.members, journal.committed + 1),
         true <- elem(previous, 0) < elem(target, 0),
         false <- rolled_back?(journal.lineage, previous),
         true <- ancestor?(journal, previous),
         {:ok, kind} <- kind(journal, previous, target) do
      # The peer supplied its durable head in this session. It resolves the
      # previous uncertainty before another candidate can be introduced.
      persist(state, %{installed(previous) | candidate: {kind, target}})
    else
      _ -> reject(state, :mirror_divergent_history)
    end
  end

  def handle({:committed, target}, %{journal: journal} = state) do
    if proves?(canonical(journal), target),
      do: persist(state, installed(target)),
      else: reject(state, :mirror_divergent_history)
  end

  def handle(_action, state), do: reject(state, :mirror_invalid_lineage)

  defp kind(journal, previous, {index, _, _} = target) when index == journal.committed + 1 do
    if Journal.head(journal) == previous and valid_pending?(journal, target),
      do: {:ok, :tentative},
      else: :error
  end

  defp kind(journal, _previous, target) do
    if ancestor?(journal, target), do: {:ok, :canonical}, else: :error
  end

  defp valid_pending?(journal, target) do
    case Journal.prepared(journal) do
      :error -> true
      {:ok, entry} -> entry_cursor(entry) == target or entry.metadata.mode == :paired
    end
  end

  def entry_cursor(entry), do: {entry.op_number, entry.metadata.digest, entry.client_id}

  defp persist(%{journal: %{lineage: lineage}} = state, lineage), do: {:reply, :ok, state}

  defp persist(state, lineage) do
    case Journal.put_lineage(state.journal, lineage) do
      {:ok, journal} -> {:reply, :ok, %{state | journal: journal}}
      {:error, {:journal_io, _} = reason} -> {:stop, reason, {:error, reason}, state}
      {:error, reason} -> reject(state, reason)
    end
  end

  defp reject(state, reason), do: {:reply, {:error, reason}, state}
end
