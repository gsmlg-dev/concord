defmodule Concord.Engine.Mirror.Replica do
  @moduledoc false

  use GenServer

  alias Concord.{CommandEnvelope, CommandSchema, Compression, StateMachine}
  alias Concord.Engine.Mirror.{Checkpoint, Journal, Lineage, Projection, Retention, Transfer}
  alias Concord.StateMachine.Core
  alias Concord.StateMachine.Core.{Catalog, Context}
  alias Concord.StateMachine.Observer
  alias Concord.Sync.Dispatcher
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
    config = Projection.open(config)

    case Journal.open(config) do
      {:ok, journal} -> start_replica(config, journal)
      {:error, reason} -> {:stop, reason}
    end
  end

  defp start_replica(config, journal) do
    with {:ok, initial} <- Projection.restore(config, journal.snapshot),
         seed = if(config.checkpoint, do: Retention.attach(initial), else: initial),
         {:ok, machine} <- replay(config, journal, seed),
         :ok <- validate_pending(journal, machine),
         :ok <- Transfer.discard_staging(config) do
      project(config, machine, :all)
      :ok = Dispatcher.reset(machine.revision)

      state = %{
        config: config,
        journal: %{journal | snapshot: nil},
        machine: machine,
        session: :crypto.strong_rand_bytes(16),
        armed: false,
        paired_head: nil,
        artifact_epoch: 0,
        transfer: nil,
        checkpoint_job: nil,
        checkpoint_started: nil,
        checkpoint_error: nil,
        checkpoint_after: nil
      }

      Checkpoint.schedule(config)
      {:ok, Checkpoint.maybe_start(state)}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp replay(config, journal, initial) do
    first = journal.log.base_op_number + 1

    Enum.reduce_while(first..journal.committed//1, {:ok, initial}, fn index, {:ok, machine} ->
      with {:ok, entry} <- Journal.fetch(journal, index),
           :ok <- validate_maintenance(entry, machine) do
        pending = evaluate(entry, machine)
        {:cont, {:ok, Projection.commit(config, machine, pending.machine, pending.changes)}}
      else
        _ -> {:halt, {:error, {:mirror_invalid_replay, index}}}
      end
    end)
  end

  @doc false
  def install_checkpoint(state, payload, new_lineage) do
    with :ok <- Journal.validate_install(state.journal, payload, new_lineage),
         {:ok, machine} <- Projection.restore(state.config, payload),
         true <-
           machine.revision >= state.machine.revision and
             machine.compact_revision >= state.machine.compact_revision,
         {:ok, journal} <-
           Journal.install(
             state.journal,
             Map.update!(payload, :state_machine, &Projection.wire/1),
             new_lineage
           ) do
      machine = Retention.attach(machine)
      project(state.config, machine, :all)
      :ok = Dispatcher.reset(machine.revision)

      {:ok,
       %{
         state
         | machine: machine,
           journal: journal,
           session: :crypto.strong_rand_bytes(16),
           armed: false,
           paired_head: nil,
           artifact_epoch: state.artifact_epoch + 1,
           checkpoint_error: nil,
           checkpoint_after: nil
       }}
    else
      false -> {:error, :mirror_revision_regression}
      error -> error
    end
  end

  @impl true
  def handle_info(:checkpoint_timer, state) do
    Checkpoint.schedule(state.config)
    {:noreply, Checkpoint.tick(state)}
  end

  def handle_info({:checkpoint_chunk, ref}, state), do: Checkpoint.advance(state, ref)
  def handle_info({:transfer_timeout, ref}, state), do: Transfer.expire(ref, state)
  def handle_info(_message, state), do: {:noreply, state}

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

  defp handle_local(:checkpoint, state), do: Checkpoint.request(state)
  defp handle_local(:checkpoint_status, state), do: {:reply, Checkpoint.status(state), state}

  defp handle_local(:maintenance, state) do
    plan =
      if Lineage.active?(state.journal.lineage),
        do: Retention.plan(state.machine, state.config),
        else: :idle

    {:reply, plan, state}
  end

  defp handle_local(:cleanup_due?, state) do
    due = not state.config.checkpoint or Retention.cleanup_due?(state.machine, now())
    {:reply, due, state}
  end

  defp handle_local({:query, query}, state) do
    result = Core.query(query, state.machine, %{timestamp_ms: now()})
    {:reply, {:ok, result}, state}
  end

  defp handle_local({:prepare, head, operation}, state) do
    with true <- Journal.head(state.journal) == head,
         :ok <- validate_operation(operation, state.config.command_version),
         entry = build_entry(state, operation),
         :ok <- Journal.validate_next(state.journal, entry),
         :ok <- validate_maintenance(entry, state.machine) do
      pending = evaluate(entry, state.machine)
      publications = publications(state.config.replication_hook, pending, state.machine)

      with :ok <- admit(state, pending),
           :ok <- Journal.reserve(state.journal, entry),
           :ok <- hook(state, :before_commit, publications, state.config.local),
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
    do:
      if(Journal.prepared(state.journal) == {:ok, entry},
        do: finish(state, entry, paired?),
        else: {:reply, {:error, :mirror_prepared_conflict}, state}
      )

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
      }
      |> Map.merge(Lineage.info(state))}, state}
  end

  defp handle_peer({session, :checkpoint}, %{session: session} = state),
    do: Checkpoint.request(state)

  defp handle_peer({session, {:lineage, action}}, %{session: session} = state),
    do: Lineage.handle(action, state)

  defp handle_peer({session, {:transfer, {:begin, _} = action}}, %{session: session} = state),
    do: Transfer.handle(action, Checkpoint.cancel(state))

  defp handle_peer({session, {:transfer, action}}, %{session: session} = state),
    do: Transfer.handle(action, state)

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
    if is_nil(state.transfer) and Journal.head(state.journal) == head do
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

  defp build_entry(state, {:maintenance, op}),
    do: Journal.maintenance_entry(state.journal, state.config.local, op)

  defp build_entry(state, :owner),
    do: Journal.owner_entry(state.journal, state.config.local, now())

  defp build_entry(state, {:command, command, mode}),
    do: Journal.entry(state.journal, state.config.local, now(), command, mode)

  defp validate_operation(:owner, _version), do: :ok
  defp validate_operation({:maintenance, op}, _version), do: Retention.validate(op)

  defp validate_operation({:command, {:compare_and_swap, _, _, _, _}, _mode}, 1),
    do: {:error, {:command_version_required, 2}}

  defp validate_operation({:command, command, mode}, version) when mode in [:available, :paired],
    do: CommandSchema.validate_replay(version, command)

  defp admit(state, pending) do
    if Lineage.active?(state.journal.lineage),
      do: Retention.admit(state.machine, pending.machine, state.config),
      else: :ok
  end

  defp validate_pending(journal, machine) do
    case Journal.prepared(journal) do
      :error -> :ok
      {:ok, entry} -> validate_maintenance(entry, machine)
    end
  end

  defp validate_maintenance(%LogEntry{operation: {:mirror_compact, _, _, _, _} = op}, machine),
    do: Retention.validate(op, machine)

  defp validate_maintenance(_, _), do: :ok

  defp install(state, %LogEntry{op_number: index} = entry, mode) do
    case Journal.fetch(state.journal, index) do
      {:ok, ^entry} -> {:reply, :ok, state}
      {:ok, _conflict} -> {:reply, {:error, :mirror_divergent_history}, state}
      :compacted -> compacted_reply(state, entry)
      :error -> install_next(state, entry, mode)
    end
  end

  defp compacted_reply(state, entry) do
    if Journal.cursor(state.journal, entry.op_number) == Lineage.entry_cursor(entry),
      do: {:reply, :ok, state},
      else: {:reply, {:error, {:mirror_compacted, state.journal.log.base_op_number}}, state}
  end

  defp install_next(state, entry, mode) do
    with :ok <- Journal.validate_next(state.journal, entry),
         :ok <- validate_maintenance(entry, state.machine),
         :ok <- Journal.reserve(state.journal, entry),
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

      :compacted ->
        compacted_reply(state, entry)

      :error ->
        if Journal.prepared(state.journal) == {:ok, entry},
          do: commit_install(state, entry, evaluate(entry, state.machine), :replicate),
          else: {:reply, {:error, :mirror_prepared_conflict}, state}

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

        state = %{
          state
          | journal: journal,
            machine:
              Projection.commit(state.config, state.machine, pending.machine, pending.changes)
        }

        state =
          case mode do
            :recover ->
              artifact_epoch = state.artifact_epoch + if(replay_publications?, do: 1, else: 0)
              %{state | armed: false, paired_head: nil, artifact_epoch: artifact_epoch}

            :replicate ->
              %{state | paired_head: Journal.head(journal)}
          end

        {:reply, :ok, Checkpoint.maybe_start(state)}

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
          # The old pending entry has already been durably removed.
          # Never keep using the previous in-memory journal on failure.
          case Journal.prepare(journal, entry) do
            {:error, {:journal_io, _}} = error -> error
            {:error, reason} -> {:error, {:journal_io, reason}}
            result -> result
          end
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
       Checkpoint.maybe_start(%{
         state
         | journal: journal,
           machine:
             Projection.commit(state.config, state.machine, pending.machine, pending.changes),
           paired_head: paired_head
       })}
    else
      {:error, _reason} = error ->
        reply_error(error, state)
    end
  end

  defp evaluate(%LogEntry{operation: {:mirror_compact, _, _, _, _} = op}, machine),
    do: Map.put(Retention.evaluate(op, machine), :maintenance, true)

  defp evaluate(%LogEntry{operation: {:mirror_owner, _}}, machine),
    do: %{machine: machine, changes: [], result: :ok}

  defp evaluate(%LogEntry{operation: operation, op_number: index}, machine) do
    {:ok, version, timestamp, command} = CommandEnvelope.unwrap(operation)
    context = Context.new!(op_number: index, timestamp_ms: timestamp, command_version: version)
    {result, machine, changes} = Core.apply_with_changes(version, context, command, machine)
    %{result: result, machine: machine, changes: changes, context: context, command: command}
  end

  defp project(config, machine, changes) do
    StateMachine.materialize(machine, changes, Map.get(config, :materialized_views, :full))
  end

  defp materialize(state, %{context: context, command: command} = pending) do
    project(state.config, pending.machine, pending.changes)

    Observer.committed(
      context,
      command,
      state.machine,
      pending.machine,
      {:mirror, state.config.group},
      pending.changes
    )
  end

  defp materialize(state, %{maintenance: true} = pending),
    do: project(state.config, pending.machine, pending.changes)

  defp materialize(_state, _pending), do: :ok

  defp publications(nil, _pending, _previous), do: []

  defp publications(hook, pending, previous) do
    current = pending.machine.current

    keys =
      case pending.changes do
        :all -> Catalog.keys(current)
        changes -> for {:current, key} <- changes, do: key
      end

    for key <- keys,
        hook.tracks_key?(key),
        record = Catalog.get(current, key),
        record != Catalog.get(previous.current, key) do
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

  defp reply_error({:error, reason} = error, state)
       when reason in [:wal_capacity, :mirror_journal_limit],
       do: {:reply, error, Checkpoint.tick(state)}

  defp reply_error(error, state), do: {:reply, error, state}

  defp now, do: System.system_time(:millisecond)
end
