defmodule MirrorAcceptance do
  alias Concord.Engine.Mirror
  alias Concord.Engine.Mirror.Replica

  @primary :"a@mirror-a.test"
  @secondary :"b@mirror-b.test"
  @mib 1_048_576
  @key "synthetic/overwrite"
  @cg "/sys/fs/cgroup/"

  def run do
    run = System.fetch_env!("MIRROR_TEST_RUN")
    true = Regex.match?(~r/^[0-9a-f]{24}$/, run)
    true = node() in [@primary, @secondary]
    true = number("memory.max") == 768 * @mib
    0 = number("memory.swap.max")
    path = "/tmp/concord-test-#{run}"
    fresh = not File.dir?(path)
    phase = if fresh, do: :workload, else: :cold
    peer = if node() == @primary, do: @secondary, else: @primary
    Process.register(self(), __MODULE__)

    opts = [
      path: path,
      group: run,
      primary: @primary,
      peer: peer,
      bootstrap: fresh,
      assume_single_writer: true,
      command_version: 2,
      checkpoint: true,
      checkpoint_interval_ms: 900_000,
      retain_revisions: 256
    ]

    Logger.configure(level: :warning)
    Application.put_env(:concord, :data_dir, path, persistent: true)
    Application.put_env(:concord, :mirror, opts, persistent: true)
    {:ok, _} = Application.ensure_all_started(:concord)
    wait(fn -> match?({:ok, %{state: :mirrored, leader: @primary}}, Concord.status()) end)
    wait(fn -> counters().active end)
    true = Node.monitor(peer, true)
    report(path, :ready)

    if fresh do
      if node() == @primary do
        for n <- 1..2000 do
          :ok = Concord.put(@key, n)
          if rem(n, 500) == 0, do: report(path, n)
        end
      end

      barrier(peer, :written)
      wait(fn -> counters().compact_revision == 1744 and counters().history_count <= 257 end)
      report(path, :before)
      before_bytes = counters().wal_bytes
      # Publishing twice retires the legacy WAL that was the first predecessor.
      for _ <- 1..2 do
        previous = counters().generation
        :ok = Mirror.checkpoint()
        wait(fn -> counters().generation > previous and not counters().in_progress end)
      end

      true = counters().wal_bytes < before_bytes
      all_wals = Path.wildcard(Path.join(path, "*.wal"))
      true = length(all_wals) == 2 and Enum.sum_by(all_wals, &File.stat!(&1).size) < before_bytes
    end

    %{
      revision: 2000,
      compact_revision: 1744,
      base_op_number: head,
      committed: head,
      history_count: count,
      generation: generation,
      last_error: nil
    } = counters()

    true = count <= 257 and generation >= 2
    false = File.exists?(Path.join(path, "replica.wal"))
    {:ok, {:ok, 2000}} = Replica.call(node(), {:query, {:get, @key}})
    report(path, phase)
    barrier(peer, :checked)
    if not fresh, do: idle_check()
    report(path, :final)
    true = number("memory.current") <= 640 * @mib
    true = number("memory.peak") <= 704 * @mib
    0 = stat("memory.events", "oom")
    0 = stat("memory.events", "oom_kill")
    barrier(peer, :passed)
    IO.puts("PASS #{phase} #{node()}")
  end

  defp counters, do: Mirror.checkpoint_status().checkpoint

  defp barrier(peer, tag) do
    send({__MODULE__, peer}, {tag, node()})

    receive do
      {^tag, ^peer} -> :ok
      {:nodedown, ^peer} -> raise "peer unavailable at #{tag}"
    after
      500_000 -> raise "peer failed to reach #{tag}"
    end
  end

  defp wait(test) do
    true =
      Enum.any?(1..600, fn _ ->
        if test.() do
          true
        else
          Process.sleep(100)
          false
        end
      end)
  end

  defp idle_check do
    seconds = String.to_integer(System.fetch_env!("IDLE_SECONDS"))
    wal = counters().wal_bytes
    start = System.monotonic_time(:microsecond)
    cpu = stat("cpu.stat", "usage_usec")
    Process.sleep(seconds * 1000)
    usage = (stat("cpu.stat", "usage_usec") - cpu) / (System.monotonic_time(:microsecond) - start)
    IO.inspect(%{node: node(), seconds: seconds, idle_cpu_fraction: usage})
    ^wal = counters().wal_bytes
    if seconds >= 1800, do: true = usage <= 0.03
  end

  defp read(name), do: @cg |> Path.join(name) |> File.read!() |> String.trim()
  defp number(name), do: String.to_integer(read(name))

  defp stat(name, field) do
    read(name)
    |> String.split("\n")
    |> Map.new(fn line ->
      [key, value] = String.split(line)
      {key, String.to_integer(value)}
    end)
    |> Map.fetch!(field)
  end

  defp report(path, stage) do
    files = Map.new(File.ls!(path), fn f -> {f, File.stat!(Path.join(path, f)).size} end)

    IO.inspect(
      %{
        node: node(),
        time: DateTime.utc_now(),
        stage: stage,
        mirror: counters(),
        files: files,
        architecture: :erlang.system_info(:system_architecture),
        cgroup:
          Map.new(
            ~w(memory.max memory.swap.max memory.current memory.peak memory.events cpu.stat io.stat memory.pressure),
            &{&1, read(&1)}
          ),
        beam: :erlang.memory(),
        replica:
          Process.info(Process.whereis(Replica), [
            :message_queue_len,
            :reductions,
            :garbage_collection
          ]),
        rss_pss_kib:
          File.read!("/proc/self/smaps_rollup")
          |> String.split("\n")
          |> Enum.filter(&String.starts_with?(&1, ["Rss:", "Pss:"]))
      },
      width: :infinity,
      limit: :infinity
    )
  end
end

MirrorAcceptance.run()
