defmodule Concord.Engine.Mirror.Checkpoint do
  @moduledoc false

  alias Concord.Engine.Mirror.{Journal, Lineage, Projection, Retention}

  # v4 streams normally decode current before store. Recover the same value
  # sharing as Core.put_record. The stream reader retains the original row on
  # any exact mismatch, so normal snapshot validation still sees corruption.
  def row_sharing(%{reader: _} = config), do: Projection.builder(config)
  def row_sharing(%{materialized_views: :compact}), do: &store_projection/3
  def row_sharing(_config), do: nil

  defp store_projection(:store, %{representation: :current, current: records}, key)
       when is_map(records) do
    case Map.get(records, key) do
      %{value: value, expires_at: expiry} -> %{value: value, expires_at: expiry}
      _ -> nil
    end
  end

  defp store_projection(_field, _state, _key), do: nil

  def schedule(%{checkpoint: true, checkpoint_interval_ms: interval}),
    do: Process.send_after(self(), :checkpoint_timer, interval)

  def schedule(_), do: :ok

  def status(%{journal: journal, machine: machine} = state) do
    storage = journal.storage

    counters =
      if state.config.checkpoint,
        do: Retention.stats(machine),
        else: %{
          history_count: map_size(machine.history),
          requests_count: map_size(machine.requests)
        }

    %{
      wal_version: storage.write_version,
      checkpoint:
        Map.merge(counters, %{
          catalog: Projection.stats(state.config, machine),
          active: Lineage.active?(journal.lineage),
          interval_ms: state.config.checkpoint_interval_ms,
          generation: storage.generation,
          base_op_number: journal.log.base_op_number,
          committed: journal.committed,
          revision: machine.revision,
          compact_revision: machine.compact_revision,
          sequence: storage.sequence,
          wal_bytes: storage.wal_bytes,
          journal_bytes: journal.journal_bytes,
          journal_entries: map_size(journal.log.entries),
          checkpoint_bytes: storage.checkpoint_bytes,
          in_progress: state.checkpoint_job != nil,
          last_error: state.checkpoint_error
        })
    }
  end

  def maybe_start(%{journal: journal, config: config} = state) do
    if config.checkpoint and
         (journal.committed - journal.log.base_op_number >= config.checkpoint_ops or
            journal.storage.wal_bytes >= config.checkpoint_bytes) do
      tick(state)
    else
      state
    end
  end

  def tick(%{journal: j} = state) do
    if Lineage.active?(j.lineage) and is_nil(state.checkpoint_job) and is_nil(state.transfer) and
         (j.committed > j.log.base_op_number or
            j.storage.wal_bytes >= state.config.checkpoint_bytes) and
         (is_nil(state.checkpoint_after) or
            System.monotonic_time(:millisecond) >= state.checkpoint_after) do
      start(state)
    else
      state
    end
  end

  def request(state) do
    cond do
      not Lineage.active?(state.journal.lineage) ->
        {:reply, {:error, :mirror_checkpoint_not_negotiated}, state}

      state.transfer != nil ->
        {:reply, {:error, :mirror_transfer_in_progress}, state}

      state.checkpoint_job != nil ->
        {:reply, :ok, state}

      true ->
        next = start(state)
        result = if next.checkpoint_error, do: {:error, next.checkpoint_error}, else: :ok
        {:reply, result, next}
    end
  end

  defp start(state) do
    state = %{state | checkpoint_started: System.monotonic_time()}

    with {:ok, core} <- Projection.snapshot(state.machine),
         {:ok, journal, ticket} <- Journal.begin_checkpoint(state.journal, core) do
      :ok = Projection.pin(state.config)
      ref = make_ref()
      send(self(), {:checkpoint_chunk, ref})
      %{state | journal: journal, checkpoint_job: {ref, ticket}, checkpoint_error: nil}
    else
      {:failed, reason, journal} -> failed(%{state | journal: journal}, reason)
      {:error, {:journal_io, _} = reason} -> exit(reason)
      {:error, reason} -> failed(state, reason)
    end
  end

  def advance(%{checkpoint_job: {ref, ticket}} = state, ref) do
    case Journal.continue_checkpoint(ticket) do
      {:more, updated} ->
        send(self(), {:checkpoint_chunk, ref})
        {:noreply, %{state | checkpoint_job: {ref, updated}}}

      {:ready, ready} ->
        case Journal.finish_checkpoint(state.journal, ready) do
          {:ok, journal} ->
            :ok = Projection.unpin(state.config)
            next = %{state | journal: journal, checkpoint_job: nil, checkpoint_after: nil}
            notify(next, :ok)
            {:noreply, next}

          {:error, reason} ->
            notify(state, :publication_failed)
            {:stop, reason, state}
        end

      {:error, reason} ->
        :ok = Projection.unpin(state.config)
        {:noreply, failed(%{state | checkpoint_job: nil}, reason)}
    end
  end

  def advance(state, _stale), do: {:noreply, state}

  def cancel(%{checkpoint_job: nil} = state), do: state

  def cancel(%{checkpoint_job: {_, ticket}} = state) do
    Journal.cancel_checkpoint(ticket)
    :ok = Projection.unpin(state.config)
    notify(state, :cancelled)
    %{state | checkpoint_job: nil}
  end

  defp notify(state, outcome) do
    storage = state.journal.storage

    :telemetry.execute(
      [:concord, :mirror, :checkpoint],
      %{
        duration: System.monotonic_time() - state.checkpoint_started,
        generation: storage.generation,
        wal_bytes: storage.wal_bytes,
        checkpoint_bytes: storage.checkpoint_bytes,
        base_op_number: state.journal.log.base_op_number
      },
      %{outcome: outcome}
    )
  end

  defp failed(state, reason) do
    error = if is_atom(reason), do: reason, else: :checkpoint_failed
    notify(state, error)

    %{
      state
      | checkpoint_error: error,
        checkpoint_after: System.monotonic_time(:millisecond) + 5_000
    }
  end
end
