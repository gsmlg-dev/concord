defmodule Concord.Engine.Mirror.Retention do
  @moduledoc false

  alias Concord.StateMachine.Core
  alias Concord.StateMachine.Core.RetentionIndex

  @default_window 1_024
  @default_batch 256
  @default_history_max_bytes 32 * 1_024 * 1_024

  defdelegate attach(machine), to: RetentionIndex

  # The owner records the actual target, never a policy interpreted by a
  # replica's local configuration. The committed floor and remaining rows
  # contain the complete work queue, including across a mid-batch restart.
  def plan(machine, config) do
    machine = attach(machine)
    window = Map.get(config, :retain_revisions, @default_window)
    limit = Map.get(config, :retention_batch_size, @default_batch)
    floor = machine.compact_revision
    target = max(floor, machine.revision - window)

    if target > floor or RetentionIndex.next(machine) != :none,
      do: {:mirror_compact, 1, floor, target, limit},
      else: :idle
  end

  def validate({:mirror_compact, 1, previous, target, limit})
      when is_integer(previous) and previous >= 0 and is_integer(target) and
             target > 0 and target >= previous and limit in 1..4096,
      do: :ok

  def validate(_operation), do: {:error, :mirror_invalid_compaction}

  def validate(operation, machine) do
    with :ok <- validate(operation) do
      {:mirror_compact, 1, previous, target, _limit} = operation

      cond do
        previous != machine.compact_revision ->
          {:error, :mirror_stale_compaction}

        target >= machine.revision ->
          {:error, :mirror_invalid_compaction}

        target == previous and RetentionIndex.next(attach(machine)) == :none ->
          {:error, :mirror_stale_compaction}

        true ->
          :ok
      end
    end
  end

  def evaluate(operation, machine) do
    case validate(operation, machine) do
      :ok ->
        {:mirror_compact, 1, _previous, target, limit} = operation
        {machine, changes} = Core.compact_history(machine, target, limit)
        %{machine: machine, changes: changes, result: :ok}

      {:error, reason} ->
        raise ArgumentError, "invalid Mirror maintenance entry: #{inspect(reason)}"
    end
  end

  def cleanup_due?(machine, timestamp_ms),
    do: RetentionIndex.cleanup_due?(attach(machine), div(timestamp_ms, 1_000))

  def stats(machine) do
    index = attach(machine).statistics.retention

    %{
      history_count: map_size(machine.history),
      history_bytes: index.history_bytes,
      requests_count: map_size(machine.requests),
      requests_bytes: index.requests_bytes
    }
  end

  # Check the prospective state, which already reflects the historical
  # request eviction rules. An over-budget import can still return cached
  # results and make progress on retiring rows.
  def admit(previous, next, config) do
    before = attach(previous).statistics.retention
    after_index = attach(next).statistics.retention
    history_limit = Map.get(config, :history_max_bytes, @default_history_max_bytes)
    requests_limit = Map.get(config, :requests_max_bytes, :infinity)

    cond do
      exceeds?(after_index.history_bytes, history_limit) and
          after_index.history_bytes > before.history_bytes ->
        {:error, :mirror_history_limit}

      exceeds?(after_index.requests_bytes, requests_limit) and
          inserted_request?(before.requests, after_index.requests) ->
        {:error, :mirror_requests_limit}

      true ->
        :ok
    end
  end

  # A new receipt always has the latest revision and a fresh op number.
  # Compare those ordered keys, never two potentially large result maps.
  # Replaying a receipt or clearing the cache cannot add a new result.
  defp inserted_request?(before, subsequent) do
    not :gb_trees.is_empty(subsequent) and
      (:gb_trees.is_empty(before) or :gb_trees.largest(before) != :gb_trees.largest(subsequent))
  end

  defp exceeds?(_bytes, :infinity), do: false
  defp exceeds?(bytes, limit) when is_integer(limit) and limit > 0, do: bytes > limit
end
