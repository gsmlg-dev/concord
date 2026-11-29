defmodule Concord.Engine.Mirror.Journal do
  @moduledoc false

  alias Concord.{CommandEnvelope, CommandSchema}
  alias ViewstampedReplication.{Log, LogEntry}
  alias ViewstampedReplication.Storage.File, as: Storage

  @enforce_keys [:storage, :log, :identity, :local, :members, :initial_owner, :command_version]
  defstruct @enforce_keys ++ [committed: 0]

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
             wal_version: 2
           ),
         {:ok, recovered, storage} <- Storage.recover(storage),
         {:ok, storage} <- bind_identity(recovered, storage, config, identity),
         journal = %__MODULE__{
           storage: storage,
           log: Log.indexed(recovered.log),
           identity: identity,
           local: config.local,
           initial_owner: config.primary,
           members: config.members,
           command_version: config.command_version,
           committed: recovered.commit_number
         },
         :ok <- validate_entries(journal, recovered.log) do
      {:ok, journal}
    end
  end

  def head(journal), do: cursor(journal, journal.committed)

  def cursor(journal, 0), do: {0, journal.identity, journal.initial_owner}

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
    validate_entry(entry, index + 1, previous, journal)
  end

  def prepare(journal, entry) do
    with :ok <- validate_next(journal, entry) do
      case prepared(journal) do
        {:ok, ^entry} ->
          {:ok, journal}

        {:ok, _different} ->
          {:error, :mirror_prepared_conflict}

        :error ->
          case Storage.append(journal.storage, entry) do
            {:ok, storage} ->
              {:ok, %{journal | storage: storage, log: Log.append!(journal.log, entry)}}

            {:error, reason} ->
              {:error, {:journal_io, reason}}
          end
      end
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
      {:ok, _entry} ->
        case Storage.truncate_suffix(journal.storage, journal.committed) do
          {:ok, storage} ->
            log = Log.truncate_suffix(journal.log, journal.committed)
            {:ok, %{journal | storage: storage, log: log}}

          {:error, reason} ->
            {:error, {:journal_io, reason}}
        end

      :error ->
        {:ok, journal}
    end
  end

  defp check_path(config) do
    case File.ls(config.path) do
      {:ok, names} ->
        case names -- ["replica.wal"] do
          [] -> :ok
          _other -> {:error, :mirror_path_has_unexpected_files}
        end

      {:error, :enoent} when config.bootstrap ->
        :ok

      {:error, reason} ->
        {:error, reason}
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

  defp validate_entries(journal, %Log{base_op_number: 0, entries: entries}) do
    if Log.last_op_number(journal.log) <= journal.committed + 1 do
      result =
        Enum.reduce_while(entries, {:ok, 1, journal.identity}, fn entry, {:ok, index, previous} ->
          case validate_entry(entry, index, previous, journal) do
            :ok -> {:cont, {:ok, index + 1, entry.metadata.digest}}
            error -> {:halt, error}
          end
        end)

      case result do
        {:ok, _, _} -> :ok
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
         journal
       ) do
    with true <- owner in journal.members,
         true <- mode in [:available, :paired],
         true <- digest == entry_digest(index, owner, previous, operation, mode),
         :ok <- validate_operation(operation, journal.command_version) do
      :ok
    else
      _ -> {:error, :mirror_invalid_entry}
    end
  end

  defp validate_entry(_entry, _index, _previous, _members),
    do: {:error, :mirror_divergent_history}

  defp validate_operation({:mirror_owner, timestamp}, _version)
       when is_integer(timestamp) and timestamp >= 0,
       do: :ok

  defp validate_operation(operation, version) do
    with {:ok, ^version, _timestamp, command} <- CommandEnvelope.unwrap(operation) do
      CommandSchema.validate_replay(version, command)
    end
  end

  defp entry_digest(index, owner, previous, operation, mode),
    do: digest({index, owner, previous, operation, mode})

  defp digest(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
end
