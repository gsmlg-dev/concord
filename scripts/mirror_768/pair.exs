# Invoked only by pair.sh. No production configuration, join targets or data paths.
defmodule MirrorPair do
  alias Concord.Engine.Mirror
  alias Concord.Engine.Mirror.Replica

  @batch 100
  @window 1_024
  @mib 1_048_576

  def run([root, role, phase, rows, mode]) do
    [_, run] = Regex.run(~r/\Aconcord-pair\.([a-zA-Z0-9]{12})\z/, Path.basename(root))
    true = role in ["a", "b"] and phase in ["write", "cold"]
    primary = :"a_#{run}@127.0.0.1"
    secondary = :"b_#{run}@127.0.0.1"
    true = node() == :"#{role}_#{run}@127.0.0.1"
    count = String.to_integer(rows)
    true = (mode == "limited" and count == 285_840) or (mode == "local" and count > 200)
    config = %{root: root, count: count, primary: primary, mode: mode}
    path = Path.join([root, role, "mirror"])
    fresh = phase == "write"
    true = fresh != File.exists?(path)
    sample(config, :boot)

    # Observe the stale VM before there is a donor. It cannot serve a write.
    if not fresh and role == "a", do: await_file(root, "stale")

    opts = [
      path: path,
      group: run,
      primary: primary,
      peer: if(role == "a", do: secondary, else: primary),
      bootstrap: fresh,
      assume_single_writer: true,
      catalog_backend: :disk,
      command_version: 1,
      checkpoint: true,
      retain_revisions: @window,
      checkpoint_interval_ms: 900_000
    ]

    Logger.configure(level: :warning)
    Application.put_env(:concord, :data_dir, path, persistent: true)
    Application.put_env(:concord, :mirror, opts, persistent: true)
    {:ok, _} = Application.ensure_all_started(:concord)
    sample(config, :started)
    execute(config, phase, role)
    sample(config, :verified)
    File.touch!(Path.join(root, "#{phase}-#{role}.pass"))
    if not fresh, do: await_file(root, "cold-#{if role == "a", do: "b", else: "a"}.pass")
    IO.puts("PASS #{phase} #{node()}")

    # Stop the entire VM without an application shutdown or a final checkpoint.
    System.halt(0)
  end

  defp execute(config, "write", "b") do
    ready(config, :mirrored)
    File.touch!(Path.join(config.root, "armed"))
    wait(fn -> stats().revision == 1 end)
    verify(@batch)
  end

  defp execute(%{count: count, root: root} = config, "write", "a") do
    ready(config, :mirrored)
    await_file(root, "armed")
    :ok = Mirror.with_paired_writes(fn -> insert(1, @batch) end)
    await_file(root, "write-b.pass")
    ready(config, :degraded)
    sample(config, :degraded)

    # Leave a final committed transaction strictly beyond the checkpoint.
    cut_rows = div(count - 1, @batch) * @batch

    for first <- (@batch + 1)..cut_rows//@batch do
      last = first + @batch - 1
      insert(first, last)
      if rem(last, 25_000) == 0, do: sample(config, :write)
      if stats().in_progress, do: await_cut()
    end

    # Maintenance advances the op number without a user revision. Drain
    # the final floor movement before asserting a cut with no WAL suffix.
    # Only the next transaction and its maintenance may follow that cut.
    target = max(0, revision(cut_rows) - @window)
    wait(fn -> stats().compact_revision == target end)
    await_cut()
    sample(config, :before_checkpoint)
    :ok = Mirror.checkpoint()
    await_cut()
    %{base_op_number: cut, committed: cut, checkpoint_bytes: bytes} = stats()
    true = cut > 1 and bytes > 0
    File.write!(Path.join(root, "cut"), Integer.to_string(cut))
    sample(config, :checkpoint)
    insert(cut_rows + 1, count)
    verify(count)
    true = stats().committed > cut
  end

  defp execute(%{count: count, root: root} = config, "cold", role) do
    cut = root |> Path.join("cut") |> File.read!() |> String.to_integer()

    if role == "b" do
      verify(@batch)
      true = stats().committed < cut
      {:error, :cluster_not_ready} = Concord.put("must-not-commit", true)
      File.touch!(Path.join(root, "stale"))
    else
      %{base_op_number: ^cut, committed: head} = stats()
      true = head > cut
    end

    ready(config, :mirrored)
    sample(config, :rejoined)
    true = stats().base_op_number >= cut
    verify(count)
  end

  defp ready(%{primary: primary}, state) do
    wait(fn ->
      match?({:ok, %{state: ^state, leader: ^primary}}, Concord.status()) and stats().active
    end)
  end

  defp await_cut do
    wait(fn ->
      %{in_progress: busy, last_error: nil} = stats()
      not busy
    end)
  end

  defp await_file(root, name), do: wait(fn -> File.exists?(Path.join(root, name)) end)

  # Overall phase watchdog in pair.sh. Request and protocol deadlines stay unchanged.
  defp wait(check) do
    unless check.() do
      Process.sleep(100)
      wait(check)
    end
  end

  defp insert(first, last) do
    ops = for i <- first..last, {key, value} = row(i), do: {:put, key, value, %{}}
    expected = revision(last)

    {:ok, %{succeeded: true, revision: ^expected}} =
      Concord.Txn.commit(%{compare: [], success: ops, failure: []})

    :ok
  end

  defp verify(count) do
    expected = revision(count)

    %{
      revision: ^expected,
      history_count: 0,
      requests_count: 0,
      catalog: %{backend: :disk, rows: ^count, live_bytes: bytes}
    } = stats()

    true = bytes > 0
    :undefined = :ets.whereis(:concord_current)
    :undefined = :ets.whereis(:concord_store)

    # Public queries on a standby can route to the leader. Read this exact replica.
    Enum.each(1..count, fn i ->
      {key, value} = row(i)
      revision = revision(i)

      {:ok, {:ok, %{value: ^value, mod_revision: ^revision}}} =
        Replica.call(node(), {:query, {:get_record, key}})

      :ok
    end)
  end

  defp revision(i), do: div(i - 1, @batch) + 1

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

  defp stats, do: Mirror.checkpoint_status().checkpoint

  defp sample(config, stage) do
    status = File.read!("/proc/self/status")
    [_, rss] = Regex.run(~r/^VmRSS:\s+(\d+) kB/m, status)
    [_, hwm] = Regex.run(~r/^VmHWM:\s+(\d+) kB/m, status)

    IO.inspect(
      %{
        node: node(),
        time: DateTime.utc_now(),
        stage: stage,
        rss: String.to_integer(rss) * 1024,
        rss_peak: String.to_integer(hwm) * 1024,
        beam: :erlang.memory(:total),
        cgroup: memory(config.mode),
        mirror: if(stage != :boot, do: stats())
      },
      width: :infinity
    )
  end

  defp memory("local"), do: :unchecked

  defp memory("limited") do
    [_, path] = Regex.run(~r/^0::(.+)$/m, File.read!("/proc/self/cgroup"))
    read = fn file -> File.read!(Path.join(["/sys/fs/cgroup", path, file])) end
    number = fn file -> read.(file) |> String.trim() |> String.to_integer() end
    true = number.("memory.max") == 768 * @mib
    0 = number.("memory.swap.max")
    %{"oom" => 0, "oom_kill" => 0} = fields(read.("memory.events"))
    %{"anon" => anon, "file" => file} = fields(read.("memory.stat"))

    %{
      group: path,
      current: number.("memory.current"),
      peak: number.("memory.peak"),
      anon: anon,
      file: file
    }
  end

  defp fields(text) do
    Map.new(String.split(text, "\n", trim: true), fn line ->
      [field, value] = String.split(line)
      {field, String.to_integer(value)}
    end)
  end
end

MirrorPair.run(System.argv())
