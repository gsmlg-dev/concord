defmodule Concord.Engine.Mirror.Coordinator do
  @moduledoc false

  use GenServer

  alias Concord.Deadline
  alias Concord.Engine.Mirror.Replica
  alias ViewstampedReplication.LogEntry

  @interval 200
  @background_timeout 2_000
  @catchup_batch 16

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  def call(target, request, timeout) when target == node(), do: call_local(request, timeout)

  def call(target, request, timeout) do
    :erpc.call(target, __MODULE__, :call_local, [request, timeout], timeout)
  catch
    :error, {:erpc, :timeout} -> {:error, :timeout}
    :error, {:erpc, :noconnection} -> {:error, :cluster_not_ready}
    :exit, _reason -> {:error, :cluster_not_ready}
  end

  def call_local(request, timeout) do
    deadline = Deadline.start(timeout: timeout)
    GenServer.call(__MODULE__, {request, deadline}, timeout)
  catch
    :exit, {:timeout, _details} -> {:error, :timeout}
    :exit, _reason -> {:error, :cluster_not_ready}
  end

  @impl true
  def init(config) do
    send(self(), :synchronize)
    {:ok, %{config: config, recovery: nil, recovered: nil, dirty: 0}}
  end

  @impl true
  def handle_call({request, deadline}, {caller, _tag}, state) do
    with true <- node(caller) == state.config.local,
         :ok <- Deadline.check(deadline) do
      handle_request(request, state, deadline)
    else
      false -> {:reply, {:error, :mirror_wrong_peer}, state}
      error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_info(:synchronize, state) do
    deadline = Deadline.start(timeout: @background_timeout)

    state =
      case route(state.config, deadline) do
        {:ok, %{remote: remote, leader: leader} = route} when not is_nil(remote) ->
          if leader == state.config.local do
            maintain(state, route, deadline)
          else
            discard_stale_prepare(state, route, deadline)
            state
          end

        _unavailable ->
          state
      end

    Process.send_after(self(), :synchronize, @interval)
    {:noreply, state}
  end

  def handle_info({ref, result}, %{recovery: %{ref: ref, stamp: stamp}} = state) do
    Process.demonitor(ref, [:flush])
    recovered = if result == :ok, do: stamp
    {:noreply, %{state | recovery: nil, recovered: recovered}}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{recovery: %{ref: ref}} = state),
    do: {:noreply, %{state | recovery: nil, recovered: nil}}

  @impl true
  def format_status(status) do
    status
    |> Map.replace(:message, :redacted)
    |> Map.replace(:log, [])
  end

  defp handle_request(:status, state, deadline) do
    result =
      with {:ok, route} <- route(state.config, deadline) do
        status(state.config, route, deadline)
      end

    {:reply, result, state}
  end

  defp handle_request(:routing_status, state, deadline) do
    result =
      with {:ok, route} <- route(state.config, deadline) do
        {:ok, routing_status(state.config, route)}
      end

    {:reply, result, state}
  end

  defp handle_request(:cleanup_expired_if_mirrored, state, deadline) do
    with {:ok, route} <- route(state.config, deadline),
         :ok <- local_leader(route, state.config),
         %{local: %{armed: true, head: head}, remote: %{armed: true, head: head}} <- route,
         :error <- local(state.config, :prepared, deadline) do
      {reply, state} = write(state, route, {:command, :cleanup_expired, :paired}, deadline)
      {:reply, reply, state}
    else
      _ -> {:reply, {:ok, {:ok, 0}}, state}
    end
  end

  defp handle_request(request, state, deadline) do
    with {:ok, route} <- route(state.config, deadline),
         :ok <- local_leader(route, state.config),
         {:ok, route} <- catch_up_leader(route, state.config, deadline),
         :ok <- latest_leader(route) do
      execute(request, route, state, deadline)
    else
      error -> {:reply, error, state}
    end
  end

  defp execute({:query, query}, _route, state, deadline) do
    {:reply, local(state.config, {:query, query}, deadline), state}
  end

  defp execute({:command, _command, mode} = operation, route, state, deadline) do
    if write_ready?(route, mode) do
      case resolve_prepared(state, route, deadline) do
        {:ok, state} ->
          with {:ok, route} <- route(state.config, deadline),
               :ok <- local_leader(route, state.config),
               :ok <- latest_leader(route),
               true <- write_ready?(route, mode) do
            {reply, state} = write(state, route, operation, deadline)
            {:reply, reply, state}
          else
            false -> {:reply, {:error, :cluster_not_ready}, state}
            error -> {:reply, error, state}
          end

        {error, state} ->
          {:reply, error, state}
      end
    else
      {:reply, {:error, :cluster_not_ready}, state}
    end
  end

  defp route(config, deadline) do
    with {:ok, local} <- local(config, :info, deadline) do
      case Replica.call(config.peer, :info, Deadline.remaining(deadline)) do
        {:ok, remote} ->
          with :ok <- verify_prefix(config, local, remote, deadline) do
            {:ok, %{local: local, remote: remote, leader: choose_leader(config, local, remote)}}
          end

        {:error, :peer_unavailable} ->
          {:ok, %{local: local, remote: nil, leader: if(local.armed, do: config.local)}}

        error ->
          error
      end
    end
  end

  defp verify_prefix(
         config,
         %{identity: identity} = local,
         %{identity: identity} = remote,
         deadline
       ) do
    {local_index, _, _} = local.head
    {remote_index, _, _} = remote.head

    cond do
      local_index < remote_index ->
        verify_cursor(remote(config, remote, {:cursor, local_index}, deadline), local.head)

      local_index > remote_index ->
        verify_cursor(
          local(config, {local.session, {:cursor, remote_index}}, deadline),
          remote.head
        )

      true ->
        verify_cursor(local.head, remote.head)
    end
  end

  defp verify_prefix(_config, _local, _remote, _deadline), do: {:error, :mirror_identity_mismatch}

  defp verify_cursor(cursor, cursor), do: :ok
  defp verify_cursor({:error, _reason} = error, _expected), do: error
  defp verify_cursor(_cursor, _expected), do: {:error, :mirror_divergent_history}

  defp choose_leader(config, %{armed: true}, %{armed: false}), do: config.local
  defp choose_leader(config, %{armed: false}, %{armed: true}), do: config.peer

  defp choose_leader(_config, %{head: local}, %{head: remote}) do
    {_index, _digest, leader} = max(local, remote)
    leader
  end

  defp local_leader(%{leader: nil}, _config), do: {:error, :cluster_not_ready}
  defp local_leader(%{leader: leader}, %{local: leader}), do: :ok
  defp local_leader(%{leader: leader}, _config), do: {:redirect, leader}

  defp latest_leader(%{remote: nil}), do: :ok

  defp latest_leader(%{local: %{head: {index, _, _}}, remote: %{head: {other_index, _, _}}})
       when index >= other_index,
       do: :ok

  defp latest_leader(_route), do: {:error, :cluster_not_ready}

  defp status(config, route, deadline) do
    with {:ok, {:ok, storage}} <- local(config, {:query, :stats}, deadline) do
      {:ok,
       Map.merge(routing_status(config, route), %{
         engine: :mirror,
         command_version: config.command_version,
         wal_version: 2,
         storage: storage,
         cluster: %{
           status: if(route.leader, do: :normal, else: :recovering),
           primary: route.leader,
           members: config.members,
           group_id: config.group
         }
       })}
    end
  end

  defp routing_status(config, route) do
    {index, _digest, _owner} = route.local.head

    %{
      state: fault_state(route),
      node: config.local,
      leader: route.leader,
      peer: config.peer,
      armed: route.local.armed,
      peer_armed: route.remote != nil and route.remote.armed,
      index: index
    }
  end

  defp fault_state(%{local: %{armed: true}, remote: nil}), do: :degraded

  defp fault_state(%{local: %{armed: true} = local, remote: %{armed: true} = remote}) do
    newer = if local.head > remote.head, do: local, else: remote

    if local.head == remote.head or newer.head == newer.paired_head,
      do: :mirrored,
      else: :recovering
  end

  defp fault_state(_route), do: :recovering

  defp maintain(state, route, deadline) do
    config = state.config

    with {:ok, route} <- catch_up_leader(route, config, deadline),
         :ok <- local_leader(route, config),
         :ok <- latest_leader(route),
         {:ok, state} <- resolve_prepared(state, route, deadline) do
      maintain_standby(state, deadline)
    else
      {_error, new_state} when is_map(new_state) -> new_state
      _error -> state
    end
  end

  defp maintain_standby(state, deadline) do
    config = state.config

    with {:ok, route} <- route(config, deadline),
         :ok <- local_leader(route, config),
         %{remote: remote} when not is_nil(remote) <- route,
         :ok <- push_suffix(config, route, deadline),
         {:ok, route} <- route(config, deadline),
         :ok <- local_leader(route, config),
         %{local: %{head: head}, remote: %{head: head}} <- route do
      maintain_pair(state, route, deadline)
    else
      _recovering_or_unavailable -> state
    end
  end

  defp maintain_pair(state, route, deadline) do
    {_, _, previous_leader} = route.local.head

    cond do
      previous_leader != state.config.local ->
        {_result, state} = write(state, route, :owner, deadline)
        state

      route.local.armed and route.remote.armed ->
        state

      true ->
        maybe_arm(state, route, deadline)
    end
  end

  defp maybe_arm(state, route, deadline) do
    config = state.config
    stamp = {route.remote.session, route.local.artifact_epoch, state.dirty}

    cond do
      is_nil(config.replication_hook) or state.recovered == stamp ->
        head = route.local.head

        with :ok <- local(config, {route.local.session, {:arm, head}}, deadline) do
          remote(config, route.remote, {:arm, head}, deadline)
        end

        state

      is_nil(state.recovery) ->
        task =
          Task.Supervisor.async_nolink(Concord.Engine.Mirror.RecoverySupervisor, fn ->
            config.replication_hook.recover_peer(config.peer)
          end)

        %{state | recovery: %{ref: task.ref, stamp: stamp}}

      true ->
        state
    end
  end

  defp discard_stale_prepare(state, route, deadline) do
    config = state.config

    with true <- route.local.head == route.remote.head,
         {:ok, %LogEntry{client_id: owner}, _tracked} when owner == config.local <-
           local(config, :prepared, deadline) do
      local(config, :discard_prepared, deadline)
    end
  end

  defp catch_up_leader(%{remote: nil} = route, _config, _deadline), do: {:ok, route}

  defp catch_up_leader(route, config, deadline) do
    {local_index, _, _} = route.local.head
    {remote_index, _, _} = route.remote.head

    if local_index < remote_index do
      with :ok <-
             transfer(local_index, remote_index, fn index ->
               with {:ok, entry} <- remote(config, route.remote, {:fetch, index}, deadline) do
                 local(config, {:install, entry}, deadline)
               end
             end) do
        route(config, deadline)
      end
    else
      {:ok, route}
    end
  end

  defp push_suffix(config, route, deadline) do
    {local_index, _, _} = route.local.head
    {remote_index, _, _} = route.remote.head

    transfer(remote_index, local_index, fn index ->
      with {:ok, entry} <- local(config, {route.local.session, {:fetch, index}}, deadline) do
        remote(config, route.remote, {:install, entry}, deadline)
      end
    end)
  end

  defp transfer(from, to, action) do
    Enum.reduce_while((from + 1)..min(to, from + @catchup_batch)//1, :ok, fn index, :ok ->
      case action.(index) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp resolve_prepared(state, route, deadline) do
    case local(state.config, :prepared, deadline) do
      {:ok, entry, publications?} ->
        case publish_prepared(state, route, entry, publications?, deadline) do
          {{:ok, _result}, state} -> {:ok, state}
          {error, state} -> {error, state}
        end

      :error ->
        {:ok, state}

      error ->
        {error, state}
    end
  end

  defp publish_prepared(state, route, entry, publications?, deadline) do
    config = state.config

    case {entry.client_id == config.local, entry.metadata.mode, route.remote} do
      {true, :paired, nil} ->
        # An undelivered paired prepare cannot authorize a local commit.
        discard_prepare(state, {:ok, :discarded}, deadline)

      {true, :paired, %{head: peer_head}} when peer_head != route.local.head ->
        discard_prepare(state, {:ok, :discarded}, deadline)

      {false, :paired, nil} ->
        # An incoming prepare was sent only after the other journal synced it.
        finish_degraded(state, entry, publications?, deadline)

      {false, :paired, _peer} ->
        # The selected owner and its peer are still connected. A committed
        # predecessor would already have been installed by catch-up.
        discard_prepare(state, {:ok, :discarded}, deadline)

      _ ->
        publish(state, route, entry, publications?, deadline)
    end
  end

  defp write(state, route, operation, deadline) do
    case local(state.config, {:prepare, route.local.head, operation}, deadline) do
      {:ok, entry, publications?} -> publish(state, route, entry, publications?, deadline)
      error -> {error, state}
    end
  end

  defp publish(
         state,
         route,
         %LogEntry{metadata: %{mode: :paired}} = entry,
         _publications,
         deadline
       ) do
    config = state.config

    with :ok <- replicate(config, route, entry, deadline),
         {:ok, _reply} = result <- local(config, {:finish, entry, true}, deadline),
         :ok <- remote(config, route.remote, {:finalize, entry}, deadline) do
      {result, state}
    else
      {:error, {:mirror_artifacts_unavailable, _reason}} = error ->
        discard_prepare(state, error, deadline)

      error when error in [:degraded, {:error, :peer_unavailable}] ->
        {{:error, :cluster_not_ready}, state}

      error ->
        {error, state}
    end
  end

  defp publish(state, route, entry, publications?, deadline) do
    config = state.config

    case replicate(config, route, entry, deadline) do
      :ok ->
        {local(config, {:finish, entry, true}, deadline), state}

      :degraded when route.local.armed ->
        case quarantine_lagging_peer(config, route.remote, deadline) do
          :ok -> finish_degraded(state, entry, publications?, deadline)
          error -> {error, state}
        end

      {:error, {:mirror_artifacts_unavailable, _reason}}
      when route.local.armed and not route.remote.armed ->
        finish_degraded(state, entry, publications?, deadline)

      {:error, {:mirror_artifacts_unavailable, _reason}} = error ->
        discard_prepare(state, error, deadline)

      :degraded ->
        {{:error, :cluster_not_ready}, state}

      {:error, :peer_unavailable} ->
        {{:error, :cluster_not_ready}, state}

      {:error, _reason} = error ->
        {error, state}
    end
  end

  defp replicate(config, %{local: %{head: head}, remote: %{head: head} = remote}, entry, deadline) do
    remote(config, remote, {:accept, entry}, deadline)
  end

  defp replicate(_config, _route, _entry, _deadline), do: :degraded

  defp quarantine_lagging_peer(config, %{armed: true, head: head} = peer, deadline),
    do: remote(config, peer, {:disarm, head}, deadline)

  defp quarantine_lagging_peer(_config, _peer, _deadline), do: :ok

  defp write_ready?(%{local: %{armed: true}}, :available), do: true
  defp write_ready?(%{local: %{head: head}, remote: %{head: head}}, :available), do: true

  defp write_ready?(%{local: %{head: head}, remote: %{head: head}}, :paired),
    do: true

  defp write_ready?(_route, _mode), do: false

  defp discard_prepare(state, reply, deadline) do
    case local(state.config, :discard_prepared, deadline) do
      :ok -> {reply, state}
      error -> {error, state}
    end
  end

  defp finish_degraded(state, entry, publications?, deadline) do
    state = if publications?, do: %{state | dirty: state.dirty + 1}, else: state
    {local(state.config, {:finish, entry, false}, deadline), state}
  end

  defp local(config, message, deadline),
    do: Replica.call(config.local, message, Deadline.remaining(deadline))

  defp remote(config, remote, message, deadline),
    do: Replica.call(config.peer, {remote.session, message}, Deadline.remaining(deadline))
end
