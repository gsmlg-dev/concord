defmodule Concord.Engine.Mirror.Replica do
  @moduledoc false

  use GenServer

  alias Concord.{CommandEnvelope, CommandSchema, Compression, StateMachine}
  alias Concord.Engine.Mirror.Journal
  alias Concord.StateMachine.Core
  alias Concord.StateMachine.Core.Context
  alias Concord.StateMachine.Observer
  alias ViewstampedReplication.LogEntry

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  def call(target, message, timeout \\ 5_000) do
    GenServer.call({__MODULE__, target}, message, timeout)
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, {{:nodedown, ^target}, _call} -> {:error, :peer_unavailable}
    :exit, {:noproc, _call} -> {:error, :peer_unavailable}
    :exit, {:normal, _call} -> {:error, :peer_unavailable}
    :exit, {:shutdown, _call} -> {:error, :peer_unavailable}
    :exit, _reason -> {:error, :mirror_replica_call_failed}
  end

  @impl true
  def init(config) do
    case Journal.open(config) do
      {:ok, journal} -> start_replica(config, journal)
      {:error, reason} -> {:stop, reason}
    end
  end

  defp start_replica(config, journal) do
    machine =
      Enum.reduce(1..journal.committed//1, Core.init(), fn index, machine ->
        {:ok, entry} = Journal.fetch(journal, index)
        evaluate(entry, machine).machine
      end)

    StateMachine.materialize(machine)

    {:ok,
     %{
       config: config,
       journal: journal,
       machine: machine,
       session: :crypto.strong_rand_bytes(16),
       armed: false,
       paired_head: nil,
       artifact_epoch: 0
     }}
  end

  @impl true
  def handle_call(message, {pid, _tag}, state) do
    caller = node(pid)

    cond do
      caller == state.config.local -> handle_local(message, state)
      caller == state.config.peer -> handle_peer(message, state)
      true -> {:reply, {:error, :mirror_wrong_peer}, state}
    end
  end

  @impl true
  def format_status(status) do
    status
    |> Map.replace(:state, :redacted)
    |> Map.replace(:message, :redacted)
    |> Map.replace(:log, [])
  end

  defp handle_local({:query, query}, state) do
    result = Core.query(query, state.machine, %{timestamp_ms: now()})
    {:reply, {:ok, result}, state}
  end

  defp handle_local({:prepare, head, operation}, state) do
    with true <- Journal.head(state.journal) == head,
         :ok <- validate_operation(operation, state.config.command_version) do
      entry = build_entry(state, operation)
      pending = evaluate(entry, state.machine)
      publications = publications(state.config.replication_hook, pending, state.machine)

      with :ok <- hook(state, :before_commit, publications, state.config.local),
           {:ok, journal} <- Journal.prepare(state.journal, entry) do
        {:reply, {:ok, entry, publications != []}, %{state | journal: journal}}
      else
        {:error, _reason} = error -> reply_error(error, state)
      end
    else
      false -> {:reply, {:error, :mirror_head_changed}, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp handle_local({:finish, %LogEntry{} = entry, paired?}, state),
    do: finish(state, entry, paired?)

  defp handle_local(:prepared, state) do
    pending =
      case Journal.prepared(state.journal) do
        {:ok, entry} ->
          result = evaluate(entry, state.machine)
          tracked? = publications(state.config.replication_hook, result, state.machine) != []
          {:ok, entry, tracked?}

        :error ->
          :error
      end

    {:reply, pending, state}
  end

  defp handle_local(:discard_prepared, state) do
    case Journal.discard_prepared(state.journal) do
      {:ok, journal} -> {:reply, :ok, %{state | journal: journal}}
      {:error, _reason} = error -> reply_error(error, state)
    end
  end

  defp handle_local({:install, %LogEntry{} = entry}, state), do: install(state, entry, :recover)

  defp handle_local(message, state), do: handle_peer(message, state)

  defp handle_peer(:info, state) do
    {:reply,
     {:ok,
      %{
        head: Journal.head(state.journal),
        session: state.session,
        armed: state.armed,
        paired_head: state.paired_head,
        artifact_epoch: state.artifact_epoch,
        identity: state.journal.identity
      }}, state}
  end

  defp handle_peer({session, {:cursor, index}}, %{session: session} = state),
    do: {:reply, Journal.cursor(state.journal, index), state}

  defp handle_peer({session, {:fetch, index}}, %{session: session} = state),
    do: {:reply, Journal.fetch(state.journal, index), state}

  defp handle_peer(
         {session, {:accept, %LogEntry{client_id: leader} = entry}},
         %{session: session} = state
       )
       when leader == state.config.peer,
       do: install(state, entry, :replicate)

  defp handle_peer(
         {session, {:finalize, %LogEntry{client_id: leader, metadata: %{mode: :paired}} = entry}},
         %{session: session} = state
       )
       when leader == state.config.peer,
       do: finalize_incoming(state, entry)

  defp handle_peer({session, {:install, %LogEntry{} = entry}}, %{session: session} = state),
    do: install(state, entry, :recover)

  defp handle_peer({session, {:arm, head}}, %{session: session} = state) do
    if Journal.head(state.journal) == head do
      {:reply, :ok, %{state | armed: true, paired_head: head}}
    else
      {:reply, {:error, :mirror_head_changed}, state}
    end
  end

  defp handle_peer({session, {:disarm, head}}, %{session: session} = state) do
    if Journal.head(state.journal) == head do
      {:reply, :ok, %{state | armed: false, paired_head: nil}}
    else
      {:reply, {:error, :mirror_head_changed}, state}
    end
  end

  defp handle_peer(_message, state), do: {:reply, {:error, :mirror_stale_session}, state}

  defp build_entry(state, :owner),
    do: Journal.owner_entry(state.journal, state.config.local, now())

  defp build_entry(state, {:command, command, mode}),
    do: Journal.entry(state.journal, state.config.local, now(), command, mode)

  defp validate_operation(:owner, _version), do: :ok

  defp validate_operation({:command, {:compare_and_swap, _, _, _, _}, _mode}, 1),
    do: {:error, {:command_version_required, 2}}

  defp validate_operation({:command, command, mode}, version) when mode in [:available, :paired],
    do: CommandSchema.validate_replay(version, command)

  defp install(state, %LogEntry{op_number: index} = entry, mode) do
    case Journal.fetch(state.journal, index) do
      {:ok, ^entry} -> {:reply, :ok, state}
      {:ok, _conflict} -> {:reply, {:error, :mirror_divergent_history}, state}
      :error -> install_next(state, entry, mode)
    end
  end

  defp install_next(state, entry, mode) do
    with :ok <- Journal.validate_next(state.journal, entry),
         pending = evaluate(entry, state.machine),
         :ok <- before_install(state, entry, pending, mode),
         {:ok, journal} <- prepare_remote(state.journal, entry, mode) do
      state = %{state | journal: journal}

      if mode == :replicate and entry.metadata.mode == :paired do
        {:reply, :ok, state}
      else
        commit_install(state, entry, pending, mode)
      end
    else
      {:error, _reason} = error -> reply_error(error, state)
    end
  end

  defp finalize_incoming(state, %LogEntry{op_number: index} = entry) do
    case Journal.fetch(state.journal, index) do
      {:ok, ^entry} ->
        {:reply, :ok, state}

      :error ->
        commit_install(state, entry, evaluate(entry, state.machine), :replicate)

      {:ok, _conflict} ->
        {:reply, {:error, :mirror_divergent_history}, state}
    end
  end

  defp commit_install(state, entry, pending, mode) do
    case Journal.commit(state.journal, entry) do
      {:ok, journal} ->
        materialize(state, pending)

        replay_publications? =
          mode == :recover and
            publications(state.config.replication_hook, pending, state.machine) != []

        state = %{state | journal: journal, machine: pending.machine}

        state =
          case mode do
            :recover ->
              artifact_epoch = state.artifact_epoch + if(replay_publications?, do: 1, else: 0)
              %{state | armed: false, paired_head: nil, artifact_epoch: artifact_epoch}

            :replicate ->
              %{state | paired_head: Journal.head(journal)}
          end

        {:reply, :ok, state}

      {:error, _reason} = error ->
        reply_error(error, state)
    end
  end

  defp before_install(state, _entry, pending, :replicate) do
    publications = publications(state.config.replication_hook, pending, state.machine)
    hook(state, :before_replicate, publications, state.config.peer)
  end

  defp before_install(_state, _entry, _pending, :recover), do: :ok

  defp prepare_remote(journal, entry, mode) do
    case Journal.prepare(journal, entry) do
      {:error, :mirror_prepared_conflict} ->
        with {:ok, prepared} <- Journal.prepared(journal),
             true <- replaceable?(prepared, entry, mode),
             {:ok, journal} <- Journal.discard_prepared(journal) do
          Journal.prepare(journal, entry)
        else
          false -> {:error, :mirror_prepared_conflict}
          error -> error
        end

      result ->
        result
    end
  end

  defp replaceable?(_prepared, _entry, :recover), do: true

  defp replaceable?(
         %LogEntry{client_id: owner, metadata: %{mode: :paired}},
         %LogEntry{client_id: owner},
         :replicate
       ),
       do: true

  defp replaceable?(_prepared, _entry, _mode), do: false

  defp finish(state, entry, paired?) do
    pending = evaluate(entry, state.machine)
    publications = publications(state.config.replication_hook, pending, state.machine)

    with :ok <- hook(state, :before_commit, publications, state.config.local),
         {:ok, journal} <- Journal.commit(state.journal, entry) do
      materialize(state, pending)
      paired_head = if paired?, do: Journal.head(journal)

      {:reply, {:ok, pending.result},
       %{state | journal: journal, machine: pending.machine, paired_head: paired_head}}
    else
      {:error, _reason} = error ->
        reply_error(error, state)
    end
  end

  defp evaluate(%LogEntry{operation: {:mirror_owner, _}}, machine),
    do: %{machine: machine, changes: [], result: :ok}

  defp evaluate(%LogEntry{operation: operation, op_number: index}, machine) do
    {:ok, version, timestamp, command} = CommandEnvelope.unwrap(operation)
    context = Context.new!(op_number: index, timestamp_ms: timestamp, command_version: version)
    {result, machine, changes} = Core.apply_with_changes(version, context, command, machine)
    %{result: result, machine: machine, changes: changes, context: context, command: command}
  end

  defp materialize(state, %{context: context, command: command} = pending) do
    StateMachine.materialize(pending.machine, pending.changes)

    Observer.committed(
      context,
      command,
      state.machine,
      pending.machine,
      {:mirror, state.config.group},
      pending.changes
    )
  end

  defp materialize(_state, _pending), do: :ok

  defp publications(nil, _pending, _previous), do: []

  defp publications(hook, pending, previous) do
    current = pending.machine.current

    keys =
      case pending.changes do
        :all -> Map.keys(current)
        changes -> for {:current, key} <- changes, do: key
      end

    for key <- keys,
        hook.tracks_key?(key),
        record = Map.get(current, key),
        record != Map.get(previous.current, key) do
      {key, Compression.decompress(record.value)}
    end
  end

  defp hook(_state, _operation, [], _source), do: :ok

  defp hook(state, operation, publications, source) do
    case apply(state.config.replication_hook, operation, [publications, source]) do
      :ok -> :ok
      {:error, reason} -> {:error, {:mirror_artifacts_unavailable, reason}}
    end
  end

  # A failing disk write can have reached stable storage before the error became
  # observable. Recover the WAL before allowing another write at that position.
  defp reply_error({:error, {:journal_io, _reason} = error}, state),
    do: {:stop, error, {:error, error}, state}

  defp reply_error(error, state), do: {:reply, error, state}

  defp now, do: System.system_time(:millisecond)
end
