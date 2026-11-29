defmodule Concord.MirrorFailoverTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @moduletag timeout: 90_000

  @hook_source """
  defmodule ConcordTestMirrorHook do
    @behaviour Concord.Engine.Mirror

    def tracks_key?(key), do: String.starts_with?(key, "artifact:")
    def before_commit(_publications, _leader), do: :ok

    def before_replicate(_publications, _leader) do
      case Application.get_env(:concord, :test_replication_hook, :ok) do
        {:pause, path} ->
          File.write!(path, "entered")
          receive do
            :continue_replication -> :ok
          end

        result ->
          result
      end
    end

    def recover_peer(_peer), do: Application.get_env(:concord, :test_recovery_hook, :ok)

    def put_paired(key, value) do
      Concord.Engine.Mirror.with_paired_writes(fn -> Concord.put(key, value) end)
    end
  end
  """

  test "either ingress commits on both hosts, survives loss, and catches up before taking over",
       %{tmp_dir: root} do
    token = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    first = :"a_#{token}@127.0.0.1"
    second = :"b_#{token}@127.0.0.1"

    a = boot(first, second, first, root, true)
    assert {:error, _} = call(a, Concord, :put, ["premature", "a", [timeout: 300]])

    b = boot(second, first, first, root, true)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)

    assert :ok = call(b, Concord, :put, ["overwritten", 1])
    assert :ok = call(a, Concord, :put, ["deleted", 1])
    assert {:ok, 1} = call(b, Concord, :get, ["deleted"])
    assert {:ok, 1} = call(a, Concord, :get, ["overwritten"])

    crash(a)
    assert_state(b, :degraded, second)

    txn = %{
      compare: [{:value, "overwritten", :==, 1}],
      success: [{:put, "overwritten", 2, %{}}, {:delete, {:key, "deleted"}, %{}}],
      failure: []
    }

    assert {:ok, %{succeeded: true, revision: revision}} = call(b, Concord.Txn, :commit, [txn])
    recovered_a = boot(first, second, first, root, false)
    assert_state(recovered_a, :mirrored, second)
    assert_state(b, :mirrored, second)
    assert :ok = call(recovered_a, Concord, :put, ["last_ack", 3])
    crash(b)

    assert_state(recovered_a, :degraded, first)
    assert {:ok, 3} = call(recovered_a, Concord, :get, ["last_ack"])
    assert {:error, :not_found} = call(recovered_a, Concord, :get, ["deleted"])

    assert {:ok, %{value: 2, mod_revision: ^revision}} =
             call(recovered_a, Concord.KV, :get, ["overwritten", [metadata: true]])

    assert :ok = call(recovered_a, Concord, :put, ["only_on_a", 4])
    crash(recovered_a)

    # Starting the older store alone must not expose its obsolete prefix.
    stale_b = boot(second, first, first, root, false)
    assert {:error, _} = call(stale_b, Concord, :get, ["only_on_a", [timeout: 300]])
    assert {:error, _} = call(stale_b, Concord, :put, ["split", 0, [timeout: 300]])
    current_a = boot(first, second, first, root, false)
    assert_state(stale_b, :mirrored, first)
    assert_state(current_a, :mirrored, first)
    assert {:ok, 4} = call(stale_b, Concord, :get, ["only_on_a"])
    assert {:error, :not_found} = call(stale_b, Concord, :get, ["split"])
  end

  test "only winning publications require artifacts and rejoin waits for recovery", %{
    tmp_dir: root
  } do
    {first, second} = names()
    a = boot(first, second, first, root, true, hook: true)
    b = boot(second, first, first, root, true, hook: true)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)

    assert :ok = set_hook(b, :test_replication_hook, {:error, :missing})

    assert {:error, {:mirror_artifacts_unavailable, :missing}} =
             call(b, Concord, :put, ["artifact:rejected", 1])

    assert {:error, :not_found} = call(a, Concord, :get, ["artifact:rejected"])

    txn = %{
      compare: [{:value, "guard", :==, "required"}],
      success: [{:put, "artifact:never-published", 1, %{}}],
      failure: []
    }

    assert {:ok, %{succeeded: false}} = call(b, Concord.Txn, :commit, [txn])

    crash(b)
    assert_state(a, :degraded, first)
    assert :ok = call(a, Concord, :put, ["artifact:degraded", 2])
    assert :ok = set_hook(a, :test_recovery_hook, {:error, :still_syncing})

    recovering_b = boot(second, first, first, root, false, hook: true)
    assert_state(recovering_b, :recovering, first)

    assert_eventually(fn ->
      {:ok, %{index: index}} = routing_status(a)
      match?({:ok, %{index: ^index, armed: false}}, routing_status(recovering_b))
    end)

    assert :ok =
             call(recovering_b, ConcordTestMirrorHook, :put_paired, ["regular_during_recovery", 3])

    assert {:ok, %{armed: false}} = routing_status(recovering_b)

    crash(a)
    assert_state(recovering_b, :recovering, nil)
    assert {:error, :cluster_not_ready} = call(recovering_b, Concord, :put, ["too_early", 4])

    recovered_a = boot(first, second, first, root, false, hook: true)
    assert_state(recovered_a, :mirrored, first)
    assert_state(recovering_b, :mirrored, first)
    assert {:ok, 2} = call(recovering_b, Concord, :get, ["artifact:degraded"])
    assert {:ok, 3} = call(recovered_a, Concord, :get, ["regular_during_recovery"])
  end

  test "a peer commit interrupted before the original leader's acknowledgement is recovered",
       %{tmp_dir: root} do
    {first, second} = names()
    a = boot(first, second, first, root, true, hook: true)
    b = boot(second, first, first, root, true, hook: true)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)
    checkpoint = Path.join(root, "hook-entered")
    assert :ok = set_hook(b, :test_replication_hook, {:pause, checkpoint})

    caller = self()

    spawn(fn ->
      result =
        try do
          call(a, Concord, :put, ["artifact:in-flight", 1])
        catch
          :exit, reason -> {:exit, reason}
        end

      send(caller, {:interrupted_write, result})
    end)

    assert_eventually(fn -> File.exists?(checkpoint) end)

    replica = Concord.Engine.Mirror.Replica
    assert :ok = call(a, :sys, :suspend, [replica])
    assert :continue_replication = call(b, :erlang, :send, [replica, :continue_replication])

    assert_eventually(fn ->
      match?({:ok, %{head: {1, _, ^first}}}, call(b, replica, :call, [second, :info]))
    end)

    crash(a)
    assert_receive {:interrupted_write, result}, 5_000
    refute result == :ok

    assert_state(b, :degraded, second)
    assert {:ok, 1} = call(b, Concord, :get, ["artifact:in-flight"])
    assert :ok = call(b, Concord, :put, ["after_failover", 2])

    restarted = boot(first, second, first, root, false, hook: true)
    assert_state(restarted, :mirrored, second)
    assert {:ok, 1} = call(restarted, Concord, :get, ["artifact:in-flight"])
    assert {:ok, 2} = call(restarted, Concord, :get, ["after_failover"])
  end

  test "an unconfirmed paired-only prepare does not commit when the owner continues alone",
       %{tmp_dir: root} do
    {first, second} = names()
    a = boot(first, second, first, root, true, hook: true)
    b = boot(second, first, first, root, true, hook: true)
    assert_state(a, :mirrored, first)
    assert_state(b, :mirrored, first)
    hook = ConcordTestMirrorHook
    assert :ok = call(b, hook, :put_paired, ["confirmed-maintenance", 1])

    checkpoint = Path.join(root, "paired-hook-entered")
    assert :ok = set_hook(b, :test_replication_hook, {:pause, checkpoint})
    caller = self()

    spawn(fn ->
      send(caller, {:paired_result, call(a, hook, :put_paired, ["artifact:unconfirmed", 2])})
    end)

    assert_eventually(fn -> File.exists?(checkpoint) end)
    crash(b)
    assert_receive {:paired_result, {:error, _reason}}, 5_000
    assert_state(a, :degraded, first)
    assert {:error, :cluster_not_ready} = call(a, hook, :put_paired, ["alone", 3])
    assert :ok = call(a, Concord, :put, ["ordinary", 4])
    assert {:error, :not_found} = call(a, Concord, :get, ["artifact:unconfirmed"])

    restarted = boot(second, first, first, root, false, hook: true)
    assert_state(restarted, :mirrored, first)
    assert {:ok, 1} = call(restarted, Concord, :get, ["confirmed-maintenance"])
    assert {:ok, 4} = call(restarted, Concord, :get, ["ordinary"])
    assert {:error, :not_found} = call(restarted, Concord, :get, ["artifact:unconfirmed"])

    crash(a)
    assert_state(restarted, :degraded, second)
    assert {:error, :cluster_not_ready} = call(restarted, hook, :put_paired, ["standby-alone", 5])
    assert :ok = call(restarted, Concord, :put, ["promoted-ordinary", 6])
  end

  defp names do
    token = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    {:"a_#{token}@127.0.0.1", :"b_#{token}@127.0.0.1"}
  end

  defp boot(local, remote, primary, root, bootstrap?, opts \\ []) do
    [name, host] = local |> Atom.to_string() |> String.split("@")
    cookie = Path.basename(root) |> :erlang.phash2() |> Integer.to_charlist()

    {:ok, peer, ^local} =
      :peer.start(%{
        name: String.to_atom(name),
        host: String.to_charlist(host),
        longnames: true,
        connection: :standard_io,
        args: [~c"+S", ~c"2:2", ~c"+SDcpu", ~c"1", ~c"+SDio", ~c"1", ~c"-setcookie", cookie]
      })

    on_exit(fn -> if Process.alive?(peer), do: :peer.stop(peer) end)
    :ok = call(peer, :code, :add_paths, [:code.get_path()])
    path = Path.join(root, name)

    mirror_opts = [
      path: path,
      group: "test-pair",
      primary: primary,
      peer: remote,
      assume_single_writer: true,
      bootstrap: bootstrap?
    ]

    mirror_opts =
      if Keyword.get(opts, :hook, false) do
        {:ok, _apps} = call(peer, Application, :ensure_all_started, [:elixir])
        [{module, _beam}] = call(peer, Code, :compile_string, [@hook_source])
        Keyword.put(mirror_opts, :replication_hook, module)
      else
        mirror_opts
      end

    :ok = call(peer, Application, :put_env, [:concord, :data_dir, path, [persistent: true]])
    :ok = call(peer, Application, :put_env, [:concord, :mirror, mirror_opts, [persistent: true]])
    {:ok, _} = call(peer, Application, :ensure_all_started, [:concord])
    peer
  end

  defp crash(peer) do
    ref = Process.monitor(peer)
    :ok = :peer.cast(peer, :erlang, :halt, [137])
    assert_receive {:DOWN, ^ref, :process, ^peer, _reason}, 5_000
  end

  defp call(peer, mod, fun, args), do: :peer.call(peer, mod, fun, args, 10_000)

  defp routing_status(peer), do: call(peer, Concord.Engine.Mirror, :routing_status, [[]])

  defp set_hook(peer, key, result), do: call(peer, Application, :put_env, [:concord, key, result])

  defp assert_state(peer, state, owner) do
    deadline = System.monotonic_time(:millisecond) + 10_000
    poll_state(peer, state, owner, deadline)
  end

  defp poll_state(peer, state, owner, deadline) do
    result = call(peer, Concord, :status, [[timeout: 500]])

    unless match?({:ok, %{state: ^state, leader: ^owner}}, result) do
      assert System.monotonic_time(:millisecond) < deadline,
             "expected #{state} with #{owner}, last status #{inspect(result)}"

      Process.sleep(50)
      poll_state(peer, state, owner, deadline)
    end
  end

  defp assert_eventually(check) do
    assert Enum.any?(1..100, fn _attempt ->
             if check.() do
               true
             else
               Process.sleep(25)
               false
             end
           end)
  end
end
