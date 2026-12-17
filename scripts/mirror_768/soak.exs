# Local Core and physical snapshot codec exercise. No cluster, no WAL writer.
defmodule MirrorSoak do
  alias Concord.Engine.Mirror.Retention
  alias Concord.StateMachine.Core
  alias ViewstampedReplication.Storage.CheckpointStream

  @config %{retain_revisions: 256, retention_batch_size: 256}
  @round 5000
  @rounds 20
  @limit 32 * 1_048_576

  def run(width) do
    path =
      Path.join(
        System.tmp_dir!(),
        "concord-soak-" <> Base.url_encode64(:crypto.strong_rand_bytes(18))
      )

    start = System.monotonic_time(:millisecond)

    Enum.reduce(1..@rounds, Retention.attach(Core.init()), fn round, machine ->
      n = round * @round
      machine = Enum.reduce((n - @round + 1)..n, machine, &mutate(&2, width, &1))
      machine = drain(machine)
      true = machine.revision == n and machine.compact_revision == n - @config.retain_revisions
      stats = Retention.stats(machine)
      true = stats.history_bytes == :erlang.external_size(machine.history)

      if width == :churn do
        0 = map_size(machine.current)
        true = stats.history_count <= 512
      else
        true = map_size(machine.current) == min(n, width)
        true = stats.history_count <= width + 256

        for {key, record} <- machine.current do
          last = n - rem(n - String.to_integer(key) + width, width)
          ^last = record.value
          ^last = record.mod_revision
        end
      end

      {:ok, core} = Core.snapshot(machine)
      logical = %{state_machine: core, last_op_number: n}
      {:ok, bytes, hash} = CheckpointStream.write(path, logical, @limit)
      :ok = CheckpointStream.verify(path, bytes, hash)
      {:ok, ^logical} = CheckpointStream.read(path, @limit, [:safe])
      File.rm!(path)
      {:ok, restored} = Core.restore(core)
      {:ok, ^core} = Core.snapshot(restored)

      IO.puts(
        "width=#{width} writes=#{n} history=#{stats.history_count} history_bytes=#{stats.history_bytes} snapshot_bytes=#{bytes} elapsed_ms=#{System.monotonic_time(:millisecond) - start}"
      )

      Retention.attach(restored)
    end)
  end

  defp mutate(machine, :churn, n) do
    key = Integer.to_string(div(n - 1, 2))
    apply_one(machine, if(rem(n, 2) == 1, do: {:put, key, n}, else: {:delete, key}), n)
  end

  defp mutate(machine, width, n),
    do: apply_one(machine, {:put, Integer.to_string(rem(n, width)), n}, n)

  defp apply_one(machine, command, n) do
    context = Core.Context.new!(op_number: n, timestamp_ms: 1_700_000_000_000 + n)
    {_, next, _} = Core.apply_with_changes(1, context, command, machine)
    next
  end

  defp drain(machine) do
    case Retention.plan(machine, @config) do
      :idle -> machine
      op -> drain(Retention.evaluate(op, machine).machine)
    end
  end
end

Enum.each([1, 10_000, :churn], &MirrorSoak.run/1)
