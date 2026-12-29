# Issue #132. Run each mode in its own disposable cgroup and VM.
# MIRROR_VIEWS=compact elixir -pa '_build/test/lib/*/ebin' scripts/mirror_768/catalog.exs
defmodule MirrorCatalog do
  alias Concord.Engine.Mirror.{Checkpoint, Projection, Retention}
  alias Concord.StateMachine
  alias Concord.StateMachine.Core
  alias Concord.StateMachine.Core.Catalog
  alias ViewstampedReplication.Storage.CheckpointStream

  @batch 100
  @limit 1_073_741_824
  @views [:concord_store, :concord_current]

  def run do
    :ok = Application.load(:concord)
    count = String.to_integer(System.get_env("MIRROR_ROWS", "285840"))
    true = count > 0

    mode =
      case System.fetch_env!("MIRROR_VIEWS") do
        "full" -> :full
        "compact" -> :compact
        "ordered" -> :ordered
        "disk" -> :disk
      end

    if limit = System.get_env("MIRROR_LIMIT_MIB") do
      bytes = String.to_integer(limit) * 1_048_576
      ^bytes = cgroup("memory.max")
      0 = cgroup("memory.swap.max")
      true = is_integer(cgroup("memory.peak"))
    end

    IO.inspect(%{
      mode: mode,
      target: count,
      concord: Application.spec(:concord, :vsn),
      elixir: System.version(),
      otp: System.otp_release(),
      memory_max: cgroup("memory.max"),
      swap_max: cgroup("memory.swap.max")
    })

    dir = Path.join(System.tmp_dir!(), "catalog-" <> Base.encode16(:crypto.strong_rand_bytes(16)))
    File.mkdir!(dir)
    path = Path.join(dir, "rows")

    try do
      # Await exit so the writer heap and every owned ETS table are gone.
      # Both processes share the VM, allocator, page cache and cumulative cgroup peak.
      task = Task.async(fn -> write(path, count, mode) end)
      ref = Process.monitor(task.pid)
      {bytes, digest} = Task.await(task, :infinity)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      end

      :ok = CheckpointStream.verify(path, bytes, digest)
      :ok = Task.await(Task.async(fn -> restore(path, count, mode) end), :infinity)
      IO.puts("PASS mode=#{mode} rows=#{count} stream_sha256=#{Base.encode16(digest)}")
    after
      File.rm(path)
      File.rmdir!(dir)
    end
  end

  defp config(path, mode) do
    Projection.open(%{
      path: path,
      materialized_views: if(mode == :full, do: :full, else: :compact),
      catalog_backend: if(mode in [:ordered, :disk], do: mode, else: :maps)
    })
  end

  defp write(path, count, mode) do
    config = config(path, mode)
    {:ok, machine} = Projection.restore(config, nil)
    initial = Retention.attach(machine)
    :ok = StateMachine.materialize(initial, :all, config.materialized_views)
    start = System.monotonic_time(:microsecond)

    final =
      Enum.reduce(1..count//@batch, initial, fn first, state ->
        last = min(first + @batch - 1, count)
        next = insert(state, first, last, config)

        if rem(last, 25_000) == 0 or last == count do
          check(next, mode, last)
          sample(:write, last, start)
        end

        next
      end)

    start = System.monotonic_time(:microsecond)
    {:ok, snapshot} = Projection.snapshot(final)
    sample(:snapshot, count, start)

    if config.catalog_backend == :maps,
      do: IO.puts("snapshot_external_bytes=#{:erlang.external_size(snapshot)}")

    IO.inspect(Projection.stats(config, final), label: "catalog")

    start = System.monotonic_time(:microsecond)
    logical = %{state_machine: snapshot, last_op_number: final.command_count}
    {:ok, bytes, digest} = CheckpointStream.write(path, logical, @limit)
    sample(:stream_write, count, start)
    IO.puts("stream_bytes=#{bytes}")
    {bytes, digest}
  end

  defp restore(path, count, mode) do
    start = System.monotonic_time(:microsecond)
    config = config(path, mode)
    share = Checkpoint.row_sharing(config)
    {:ok, %{state_machine: snapshot}} = CheckpointStream.read(path, @limit, [:safe], share)
    sample(:stream_read, count, start)
    {:ok, restored} = Projection.restore(config, %{state_machine: snapshot})
    machine = Retention.attach(restored)
    :ok = StateMachine.materialize(machine, :all, config.materialized_views)
    check(machine, mode, count)
    sample(:process_restore, count, start)

    start = System.monotonic_time(:microsecond)
    Enum.each(1..count, &read_row(machine, &1))
    sample(:readback, count, start)
  end

  defp insert(state, first, last, config) do
    context = context(state.command_count + 1)

    ops =
      for i <- first..last do
        {key, value} = row(i)
        {:put, key, value, %{}}
      end

    spec = %{compare: [], success: ops, failure: []}

    {{:ok, %{succeeded: true}}, next, changes} =
      Core.apply_with_changes(1, context, {:txn, spec}, state)

    :ok = Retention.admit(state, next, %{})
    :ok = StateMachine.materialize(next, changes, config.materialized_views)
    Projection.commit(config, state, next, changes)
  end

  defp context(n) do
    Core.Context.new!(op_number: n, timestamp_ms: 1_799_999_999_000 + n, command_version: 1)
  end

  defp row(i) do
    hash = Base.encode16(:crypto.hash(:sha256, Integer.to_string(i)), case: :lower)
    key = "meta:index:record:" <> hash

    value = %{
      hash: hash,
      node: "a",
      version: "null",
      count: 123_456,
      seq: i,
      state: :ready,
      schema: 2,
      updated_at: "2026-12-25T00:00:00.123456Z",
      etag: binary_part(hash, 0, 32)
    }

    :erlang.binary_to_term(:erlang.term_to_binary({key, value}), [:safe])
  end

  defp check(machine, mode, rows) do
    ^rows = Catalog.size(machine.current)
    ^rows = Catalog.size(machine.store)
    0 = map_size(machine.history)
    0 = map_size(machine.requests)
    expected = if mode == :full, do: rows, else: :undefined
    Enum.each(@views, fn table -> ^expected = :ets.info(table, :size) end)
    read_row(machine, rows)
  end

  defp read_row(machine, i) do
    {key, expected} = row(i)
    revision = div(i - 1, @batch) + 1
    record = Core.query({:get_record, key}, machine, context(machine.command_count))
    {:ok, %{value: ^expected, mod_revision: ^revision}} = record
  end

  defp sample(phase, rows, start) do
    duration = System.monotonic_time(:microsecond) - start

    words =
      for table <- @views, size = :ets.info(table, :memory), is_integer(size), reduce: 0 do
        total -> total + size
      end

    IO.inspect(
      %{
        phase: phase,
        rows: rows,
        elapsed_us: duration,
        views_bytes: words * :erlang.system_info(:wordsize),
        beam_bytes: :erlang.memory(:total),
        process_bytes: elem(Process.info(self(), :memory), 1),
        rss_bytes: rss(~r/^VmRSS:\s+(\d+) kB/m),
        rss_peak_bytes: rss(~r/^VmHWM:\s+(\d+) kB/m),
        cgroup_current: cgroup("memory.current"),
        cgroup_peak: cgroup("memory.peak")
      },
      width: :infinity
    )

    :ok
  end

  defp rss(pattern) do
    with {:ok, status} <- File.read("/proc/self/status"),
         [_, kib] <- Regex.run(pattern, status) do
      String.to_integer(kib) * 1024
    else
      _ -> :unavailable
    end
  end

  defp cgroup(file) do
    with {:ok, groups} <- File.read("/proc/self/cgroup"),
         [_, path] <- Regex.run(~r/^0::(.+)$/m, groups),
         {:ok, value} <- File.read(Path.join(["/sys/fs/cgroup", path, file])) do
      case String.trim(value) do
        "max" -> :max
        bytes -> String.to_integer(bytes)
      end
    else
      _ -> :unavailable
    end
  end
end

MirrorCatalog.run()
