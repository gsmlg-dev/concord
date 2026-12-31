defmodule Concord.Engine.Mirror.Journal do
  @moduledoc false

  alias Concord.{CommandEnvelope, CommandSchema}
  alias Concord.Engine.Mirror.{Checkpoint, Lineage, Retention}
  alias ViewstampedReplication.{Log, LogEntry}
  alias ViewstampedReplication.Storage.Generation, as: Storage

  @enforce_keys [:storage, :log, :identity, :local, :members, :initial_owner, :command_version]
  defstruct @enforce_keys ++
              [
                committed: 0,
                base_cursor: nil,
                snapshot: nil,
                lineage: nil,
                journal_bytes: 0,
                journal_max_bytes: :infinity
              ]

  def open(config) do
    identity =
      digest(
        {:concord_mirror, 1, config.group, config.primary, config.members, config.command_version}
      )

    with :ok <- check_path(config),
         {:ok, storage} <-
           Storage.open(
             path: config.path,
             configuration_hash: identity,
             replica_id: config.local,
             write_version: 2,
             max_checkpoint_bytes: Map.get(config, :checkpoint_max_bytes, 536_870_912),
             wal_hard_bytes: Map.get(config, :wal_hard_bytes, :infinity)
           ),
         {:ok, recovered, storage} <- Storage.recover(storage, Checkpoint.row_sharing(config)),
         {:ok, storage} <- bind_identity(recovered, storage, config, identity),
         journal = %__MODULE__{
           storage: storage,
           log: Log.indexed(recovered.log),
           identity: identity,
           local: config.local,
           initial_owner: config.primary,
           members: config.members,
           command_version: config.command_version,
           committed: recovered.commit_number,
           journal_bytes: Enum.reduce(recovered.log.entries, 0, &(entry_size(&1) + &2)),
           journal_max_bytes: Map.get(config, :journal_max_bytes, :infinity),
           snapshot: recovered.snapshot,
           lineage: Map.get(recovered.hard_state, :mirror_lineage)
         },
         :ok <- check_protocol(config, journal),
         {:ok, cursor} <- snapshot_cursor(journal, recovered.snapshot),
         true <- elem(cursor, 0) == recovered.log.base_op_number,
         journal = %{journal | base_cursor: cursor},
         :ok <- validate_entries(journal, recovered.log),
         :ok <- check_anchors(journal) do
      {:ok, %{journal | lineage: Lineage.canonical(journal)}}
    else
      false -> {:error, :mirror_invalid_checkpoint}
      error -> error
    end
  end

  def head(journal), do: cursor(journal, journal.committed)

  def cursor(%{base_cursor: {index, _, _} = cursor}, index), do: cursor

  def cursor(journal, index) when index < journal.log.base_op_number,
    do: {:error, {:mirror_compacted, journal.log.base_op_number}}

  def cursor(journal, index) when index > 0 and index <= journal.committed do
    {:ok, %LogEntry{client_id: owner, metadata: %{digest: digest}}} =
      Log.fetch(journal.log, index)

    {index, digest, owner}
  end

  def cursor(_journal, _index), do: nil

  def fetch(journal, index) when index > 0 and index <= journal.committed do
    Log.fetch(journal.log, index)
  end

  def fetch(_journal, _index), do: :error

  def prepared(journal), do: Log.fetch(journal.log, journal.committed + 1)

  def entry(journal, owner, time, command, mode \\ :available) do
    build_entry(
      journal,
      owner,
      CommandEnvelope.wrap(time, command, journal.command_version),
      mode
    )
  end

  def owner_entry(journal, owner, time) do
    build_entry(journal, owner, {:mirror_owner, time}, :available)
  end

  def maintenance_entry(journal, owner, operation),
    do: build_entry(journal, owner, operation, :available)

  defp build_entry(journal, owner, operation, mode) do
    {index, previous, _owner} = head(journal)

    %LogEntry{
      view_number: 0,
      op_number: index + 1,
      request_number: index + 1,
      client_id: owner,
      operation: operation,
      metadata: %{
        previous: previous,
        mode: mode,
        digest: entry_digest(index + 1, owner, previous, operation, mode)
      }
    }
  end

  def validate_next(journal, entry) do
    {index, previous, _owner} = head(journal)
    validate_entry(entry, index + 1, previous, journal, elem(head(journal), 2))
  end

  def prepare(journal, entry) do
    with :ok <- validate_next(journal, entry) do
      case prepared(journal) do
        {:ok, ^entry} ->
          {:ok, journal}

        {:ok, _different} ->
          {:error, :mirror_prepared_conflict}

        :error ->
          with :ok <- reserve(journal, entry) do
            append(journal, entry)
          end
      end
    end
  end

  def reserve(journal, entry) do
    cond do
      not Lineage.active?(journal.lineage) or prepared(journal) == {:ok, entry} ->
        :ok

      journal.journal_max_bytes != :infinity and
          journal.journal_bytes + entry_size(entry) > journal.journal_max_bytes ->
        {:error, :mirror_journal_limit}

      true ->
        Storage.reserve(journal.storage, entry, 8192)
    end
  end

  # Encoded payload, including the entire pending entry. This is not RSS.
  defp entry_size(entry), do: :erlang.external_size(entry, [:deterministic])

  defp append(journal, entry) do
    case Storage.append(journal.storage, entry) do
      {:ok, storage} ->
        {:ok,
         %{
           journal
           | storage: storage,
             journal_bytes: journal.journal_bytes + entry_size(entry),
             log: Log.append!(journal.log, entry)
         }}

      {:error, reason} ->
        {:error, {:journal_io, reason}}
    end
  end

  def commit(journal, %LogEntry{op_number: index} = entry) do
    case prepared(journal) do
      {:ok, ^entry} ->
        case Storage.set_commit_number(journal.storage, index) do
          {:ok, storage} -> {:ok, %{journal | storage: storage, committed: index}}
          {:error, reason} -> {:error, {:journal_io, reason}}
        end

      _ ->
        {:error, :mirror_prepared_conflict}
    end
  end

  def discard_prepared(journal) do
    case prepared(journal) do
      {:ok, entry} ->
        case Storage.truncate_suffix(journal.storage, journal.committed) do
          {:ok, storage} ->
            log = Log.truncate_suffix(journal.log, journal.committed)

            {:ok,
             %{
               journal
               | storage: storage,
                 journal_bytes: journal.journal_bytes - entry_size(entry),
                 log: log
             }}

          {:error, reason} ->
            {:error, {:journal_io, reason}}
        end

      :error ->
        {:ok, journal}
    end
  end

  defp check_path(config) do
    case Storage.check_path(config.path) do
      {:error, :enoent} when config.bootstrap ->
        :ok

      :ok when not config.bootstrap ->
        if File.exists?(Path.join(config.path, "CURRENT")) or
             File.exists?(Path.join(config.path, "replica.wal")) do
          :ok
        else
          {:error, :mirror_bootstrap_required}
        end

      result ->
        result
    end
  end

  defp check_protocol(config, journal) do
    cond do
      not Lineage.valid?(journal.lineage, journal.members, journal.committed) ->
        {:error, :mirror_invalid_lineage}

      journal.lineage != nil and not Map.get(config, :checkpoint, false) ->
        {:error, :mirror_checkpoint_required}

      journal.storage.generation > 0 and not Lineage.active?(journal.lineage) ->
        {:error, :mirror_invalid_checkpoint}

      true ->
        :ok
    end
  end

  defp check_anchors(%{lineage: nil}), do: :ok

  defp check_anchors(%{lineage: lineage} = journal) do
    anchors =
      case lineage.candidate do
        {:canonical, cursor} -> [cursor, lineage.confirmed]
        _ -> [lineage.confirmed]
      end

    valid? =
      Enum.all?(anchors, fn {n, _, _} = anchor ->
        n < journal.log.base_op_number or cursor(journal, n) == anchor
      end)

    if valid?, do: :ok, else: {:error, :mirror_divergent_history}
  end

  defp snapshot_cursor(%{storage: %{generation: 0}} = journal, nil),
    do: {:ok, {0, journal.identity, journal.initial_owner}}

  defp snapshot_cursor(
         %{identity: id, command_version: version} = journal,
         %{
           mirror_checkpoint_version: 1,
           identity: id,
           command_version: version,
           last_op_number: index,
           cursor: {index, digest, owner} = cursor,
           state_machine: %{
             __concord_snapshot_version__: 4,
             state: %{revision: r, compact_revision: f}
           },
           revision: r,
           compact_revision: f
         }
       )
       when is_integer(index) and index >= 0 and is_binary(digest) and byte_size(digest) == 32 do
    if owner in journal.members and (index > 0 or cursor == {0, id, journal.initial_owner}),
      do: {:ok, cursor},
      else: {:error, :mirror_invalid_checkpoint}
  end

  defp snapshot_cursor(_, _), do: {:error, :mirror_invalid_checkpoint}

  def put_lineage(journal, lineage) do
    with true <- Lineage.valid?(lineage, journal.members, journal.committed),
         :ok <- check_anchors(%{journal | lineage: lineage}),
         {:ok, storage} <- Storage.persist_hard_state(journal.storage, %{mirror_lineage: lineage}) do
      {:ok, %{journal | storage: storage, lineage: lineage}}
    else
      false -> {:error, :mirror_invalid_lineage}
      {:error, :wal_capacity} = error -> error
      {:error, reason} -> {:error, {:journal_io, reason}}
    end
  end

  def snapshot(journal, %{state: machine} = core) do
    %{
      mirror_checkpoint_version: 1,
      identity: journal.identity,
      command_version: journal.command_version,
      last_op_number: journal.committed,
      cursor: head(journal),
      state_machine: core,
      revision: machine.revision,
      compact_revision: machine.compact_revision
    }
  end

  # Persist a tentative-to-canonical transition before losing its proof.
  def begin_checkpoint(journal, core) do
    lineage = Lineage.canonical(journal)

    with true <- Lineage.active?(lineage),
         {:ok, journal} <- sync_lineage(journal, lineage) do
      case Storage.begin_checkpoint(journal.storage, snapshot(journal, core)) do
        {:ok, ticket} -> {:ok, journal, {head(journal), ticket}}
        {:error, reason} -> {:failed, reason, journal}
      end
    else
      false -> {:error, :mirror_checkpoint_not_negotiated}
      {:error, _} = error -> error
    end
  end

  defp sync_lineage(journal, lineage) do
    if journal.storage.memory.hard_state[:mirror_lineage] == lineage,
      do: {:ok, journal},
      else: put_lineage(journal, lineage)
  end

  def continue_checkpoint({cursor, ticket}) do
    case Storage.continue_checkpoint(ticket, 256) do
      {status, next} when status in [:more, :ready] -> {status, {cursor, next}}
      error -> error
    end
  end

  def cancel_checkpoint({_cursor, ticket}), do: Storage.cancel_checkpoint(ticket)

  def finish_checkpoint(journal, {{index, _, _} = cursor, ticket}) do
    with true <- cursor(journal, index) == cursor,
         {:ok, log} <- Log.compact(journal.log, index),
         {:ok, storage} <- Storage.finish_checkpoint(journal.storage, ticket) do
      {:ok,
       %{
         journal
         | storage: storage,
           log: log,
           journal_bytes:
             Enum.reduce(log.entries, 0, fn {_n, entry}, sum -> sum + entry_size(entry) end),
           base_cursor: cursor,
           lineage: Lineage.canonical(journal),
           snapshot: nil
       }}
    else
      false -> {:error, {:journal_io, :stale_checkpoint}}
      {:error, reason} -> {:error, {:journal_io, reason}}
    end
  end

  def install(journal, offer, share, restore) do
    target = offer.cursor
    lineage = Lineage.installed(target)

    accept = fn snapshot ->
      with {:ok, ^target} <- snapshot_cursor(journal, snapshot),
           true <- elem(target, 0) > journal.committed and Lineage.active?(journal.lineage),
           true <- head(journal) == offer.previous,
           {:ok, machine} <- restore.(snapshot) do
        {:ok, %{mirror_lineage: lineage}, machine}
      else
        {:error, _} = error -> error
        _ -> {:error, :mirror_invalid_checkpoint}
      end
    end

    case Storage.install_staged(journal.storage, offer.bytes, offer.digest, share, accept) do
      {:ok, storage, machine} ->
        updated = %{
          journal
          | storage: storage,
            committed: elem(target, 0),
            log: storage.memory.log,
            journal_bytes: 0,
            base_cursor: target,
            lineage: lineage,
            snapshot: nil
        }

        {:ok, updated, machine}

      {:rejected, reason} when reason in [:invalid_snapshot, :invalid_checkpoint_stream] ->
        {:error, :mirror_invalid_checkpoint}

      {:rejected, reason} ->
        {:error, reason}

      {:error, reason} ->
        {:error, {:journal_io, reason}}
    end
  end

  defp bind_identity(
         %{hard_state: %{mirror_identity: {identity, local}}},
         storage,
         %{local: local},
         identity
       ),
       do: {:ok, storage}

  defp bind_identity(%{hard_state: hard_state, log: log}, storage, config, identity)
       when map_size(hard_state) == 0 do
    if config.bootstrap and Log.last_op_number(log) == 0 do
      Storage.persist_hard_state(storage, %{mirror_identity: {identity, config.local}})
    else
      {:error, :mirror_bootstrap_required}
    end
  end

  defp bind_identity(_recovered, _storage, _config, _identity),
    do: {:error, :mirror_identity_mismatch}

  defp validate_entries(journal, %Log{base_op_number: base, entries: entries}) do
    {^base, digest, owner} = journal.base_cursor

    if Log.last_op_number(journal.log) <= journal.committed + 1 do
      result =
        Enum.reduce_while(entries, {:ok, base + 1, digest, owner}, fn entry,
                                                                      {:ok, index, previous,
                                                                       leader} ->
          case validate_entry(entry, index, previous, journal, leader) do
            :ok -> {:cont, {:ok, index + 1, entry.metadata.digest, entry.client_id}}
            error -> {:halt, error}
          end
        end)

      case result do
        {:ok, _, _, _} -> :ok
        error -> error
      end
    else
      {:error, :mirror_invalid_journal}
    end
  end

  defp validate_entries(_journal, _log), do: {:error, :mirror_invalid_journal}

  defp validate_entry(
         %LogEntry{
           view_number: 0,
           op_number: index,
           request_number: index,
           client_id: owner,
           operation: operation,
           metadata: %{previous: previous, digest: digest, mode: mode}
         },
         index,
         previous,
         journal,
         leader
       ) do
    with true <- owner in journal.members,
         true <- mode in [:available, :paired],
         true <- digest == entry_digest(index, owner, previous, operation, mode),
         :ok <- validate_operation(operation, journal, owner, leader, mode) do
      :ok
    else
      _ -> {:error, :mirror_invalid_entry}
    end
  end

  defp validate_entry(_entry, _index, _previous, _journal, _leader),
    do: {:error, :mirror_divergent_history}

  defp validate_operation({:mirror_owner, timestamp}, _journal, _owner, _leader, _mode)
       when is_integer(timestamp) and timestamp >= 0,
       do: :ok

  defp validate_operation(
         {:mirror_compact, _, _, _, _} = operation,
         journal,
         owner,
         owner,
         :available
       ) do
    if Lineage.active?(journal.lineage),
      do: Retention.validate(operation),
      else: {:error, :mirror_checkpoint_not_negotiated}
  end

  defp validate_operation({:mirror_compact, _, _, _, _}, _, _, _, _),
    do: {:error, :mirror_invalid_compaction}

  defp validate_operation(operation, %{command_version: version}, _, _, _) do
    with {:ok, ^version, _timestamp, command} <- CommandEnvelope.unwrap(operation) do
      CommandSchema.validate_replay(version, command)
    end
  end

  defp entry_digest(index, owner, previous, operation, mode),
    do: digest({index, owner, previous, operation, mode})

  defp digest(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
end
