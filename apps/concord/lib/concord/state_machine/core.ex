defmodule Concord.StateMachine.Core.Context do
  @moduledoc """
  Deterministic metadata supplied by a replication adapter.

  `timestamp_ms` is captured once before an operation is replicated. Replays
  must use the same value.
  """

  @enforce_keys [:op_number, :timestamp_ms]
  defstruct [:op_number, :timestamp_ms, command_version: 1]

  @type t :: %__MODULE__{
          op_number: non_neg_integer(),
          timestamp_ms: non_neg_integer(),
          command_version: 0 | 1 | 2
        }

  @spec new!(keyword() | map()) :: t()
  def new!(attributes) do
    op_number = fetch!(attributes, :op_number)
    timestamp_ms = fetch!(attributes, :timestamp_ms)

    unless is_integer(op_number) and op_number >= 0 do
      raise ArgumentError, "op_number must be a non-negative integer"
    end

    unless is_integer(timestamp_ms) and timestamp_ms >= 0 do
      raise ArgumentError, "timestamp_ms must be a non-negative integer"
    end

    command_version = get(attributes, :command_version, 1)

    unless command_version in [0, 1, 2] do
      raise ArgumentError, "command_version must be 0, 1, or 2"
    end

    %__MODULE__{
      op_number: op_number,
      timestamp_ms: timestamp_ms,
      command_version: command_version
    }
  end

  defp get(attributes, key, default) when is_list(attributes),
    do: Keyword.get(attributes, key, default)

  defp get(attributes, key, default) when is_map(attributes),
    do: Map.get(attributes, key, default)

  defp fetch!(attributes, key) when is_list(attributes), do: Keyword.fetch!(attributes, key)
  defp fetch!(attributes, key) when is_map(attributes), do: Map.fetch!(attributes, key)
end

defmodule Concord.StateMachine.Core.State do
  @moduledoc """
  Complete immutable state of the Concord key-value service.

  Legacy and MVCC reads can use separate maps or projections of the same
  immutable catalog. Adapters keep each referenced row alive for the lifetime
  of its root. Listing indexes and statistics are rebuilt at ingress and
  omitted from snapshots.
  """

  defstruct store: %{},
            current: %{},
            history: %{},
            current_keys: {0, nil},
            history_keys: {0, nil},
            statistics: %{memory: 6, conflicts: {0, nil}, changes: %{}},
            leases: %{},
            indexes: %{},
            index_entries: %{},
            requests: %{},
            representation: :current,
            command_count: 0,
            revision: 0,
            compact_revision: 0,
            next_lease_id: 1

  # The adapter may attach working change metadata without extending the struct
  # or the persisted state. Every authoritative field remains required.
  @type t :: %{
          optional(:__concord_changes__) => %{
            optional({atom() | {:index, term()}, term()}) => true
          },
          __struct__: __MODULE__,
          store: map(),
          current: map(),
          history: map(),
          current_keys: :gb_trees.tree(),
          history_keys: :gb_trees.tree(),
          statistics: %{
            optional(:checked_projection) => {map(), map()},
            optional(:retention) => map(),
            memory: non_neg_integer(),
            conflicts: :gb_trees.tree(),
            changes: map()
          },
          leases: map(),
          indexes: map(),
          index_entries: map(),
          requests: map(),
          representation: :current | :legacy,
          command_count: non_neg_integer(),
          revision: non_neg_integer(),
          compact_revision: non_neg_integer(),
          next_lease_id: pos_integer()
        }
end

defmodule Concord.StateMachine.Core do
  @moduledoc """
  Protocol-independent deterministic Concord state machine.

  This module computes logical transitions over immutable inputs. The adapter
  supplies command time and any immutable catalog reader. It owns persistence,
  telemetry and the replication protocol.
  """

  alias Concord.CommandSchema
  alias Concord.Compression
  alias Concord.Index.Extractor
  alias Concord.KV.Record
  alias Concord.StateMachine.Core.{Catalog, Context, RetentionIndex, State}
  alias Concord.StateMachine.SnapshotValidator
  alias Concord.Txn.Result

  @snapshot_version 4
  @derived_state_fields [:current_keys, :history_keys, :statistics]
  @idempotency_cache_size 100_000
  @idempotency_retention_revisions 10_000
  @representation_conflict_sample_size 100

  @type query_context :: %{required(:timestamp_ms) => non_neg_integer()} | Context.t()

  @spec init(keyword()) :: State.t()
  def init(_opts \\ []) do
    %State{
      current_keys: :gb_trees.empty(),
      history_keys: :gb_trees.empty(),
      statistics: %{memory: 6, conflicts: :gb_trees.empty(), changes: %{}}
    }
  end

  @spec apply(Context.t(), term(), State.t()) :: {term(), State.t()}
  def apply(%Context{} = context, command, %{__struct__: State} = state) do
    case CommandSchema.validate(context.command_version, command) do
      :ok ->
        command = normalize_current_command(command)

        case ensure_current_representation(command, state) do
          :ok -> apply_current(context, command, state) |> remember_checked_projection(command)
          {:error, reason} -> {{:error, reason}, state}
        end

      {:error, :unsupported_command} ->
        {invalid_command_result(command), state}
    end
  end

  # Mirror enables these derived indexes when it activates bounded history.
  # Other engines and existing snapshots keep their original representation.
  defp apply_current(context, command, %{statistics: %{retention: _}} = state) do
    tracked? = Map.has_key?(state, :__concord_changes__)
    working = Map.put_new(state, :__concord_changes__, %{})
    {result, next} = finalize_apply(do_apply(context, command, working), working)
    next = RetentionIndex.refresh(state, next, Map.keys(next.__concord_changes__))
    {result, if(tracked?, do: next, else: Map.delete(next, :__concord_changes__))}
  end

  defp apply_current(context, command, state),
    do: finalize_apply(do_apply(context, command, state), state)

  # A protocol maintenance entry only changes the readable floor and its
  # obsolete rows. It never increments the user revision or command count.
  @doc false
  def compact_history(%State{} = state, floor, limit)
      when is_integer(floor) and floor >= state.compact_revision and
             (floor < state.revision or floor == 0) and limit in 1..4096 do
    state = RetentionIndex.attach(%{state | compact_revision: floor})
    prune_history(state, limit, [])
  end

  defp prune_history(state, 0, removed), do: {state, Enum.reverse(removed)}

  defp prune_history(state, limit, removed) do
    case RetentionIndex.next(state) do
      :none ->
        {state, Enum.reverse(removed)}

      {key, revision} = row ->
        change = {:history, row}
        next = RetentionIndex.refresh(state, delete_history(state, key, revision), [change])
        prune_history(next, limit - 1, [change | removed])
    end
  end

  @doc false
  @spec apply_legacy(Context.t(), term(), State.t()) :: {term(), State.t()}
  def apply_legacy(%Context{} = context, command, %{__struct__: State} = state) do
    {result, state} = finalize_apply(do_apply_legacy(context, command, state), state)
    {result, %{state | representation: :legacy}}
  end

  # Change tracking is adapter-local working metadata, never authoritative state or
  # snapshot data. Admission and frozen replay still use the ordinary Core paths.
  @doc false
  def apply_with_changes(version, context, command, state) do
    if incremental_command?(command) do
      working = Map.put(state, :__concord_changes__, %{})
      {result, next} = apply_version(version, context, command, working)
      {changes, next} = Map.pop(next, :__concord_changes__)
      {result, next, Map.keys(changes)}
    else
      {result, next} = apply_version(version, context, command, state)
      {result, next, :all}
    end
  end

  defp apply_version(0, context, command, state), do: apply_legacy(context, command, state)

  defp apply_version(version, context, command, state) when version in [1, 2],
    do: __MODULE__.apply(%{context | command_version: version}, command, state)

  defp incremental_command?(command)
       when is_tuple(command) and tuple_size(command) in [3, 4] and elem(command, 0) == :put,
       do: true

  defp incremental_command?(command)
       when is_tuple(command) and tuple_size(command) in [2, 3] and elem(command, 0) == :delete,
       do: true

  defp incremental_command?({:compare_and_swap, _, _, _, _}), do: true
  defp incremental_command?({:put_if, _, _, _, _}), do: true
  defp incremental_command?({:delete_if, _, _, _}), do: true
  defp incremental_command?({:touch, _, _}), do: true
  defp incremental_command?({:txn, spec}) when is_map(spec), do: true
  defp incremental_command?(_command), do: false

  defp track_change(state, table, key) do
    case state do
      %{__concord_changes__: changes} ->
        Map.put(state, :__concord_changes__, Map.put(changes, {table, key}, true))

      _ ->
        state
    end
  end

  defp finalize_apply(result, original_state) do
    case result do
      {{:error, :unsupported_command} = result, _next_state} ->
        {result, original_state}

      {result, next_state} ->
        {result, finalize_statistics(%{next_state | command_count: next_state.command_count + 1})}
    end
  end

  @doc false
  @spec apply_command(Context.t(), term(), State.t()) :: {term(), State.t()}
  def apply_command(%Context{} = context, command, %State{} = state) do
    case CommandSchema.validate(1, command) do
      :ok ->
        {result, state} = do_apply(context, normalize_current_command(command), state)
        {result, finalize_statistics(state)}

      {:error, :unsupported_command} ->
        {invalid_command_result(command), state}
    end
  end

  @doc false
  @spec apply_compatibility(Context.t(), term(), State.t()) :: {term(), State.t()}
  def apply_compatibility(%Context{} = context, command, %State{} = state) do
    case CommandSchema.validate(1, command) do
      :ok ->
        command = normalize_current_command(command)
        finalize_apply(do_apply(context, command, state), state)

      {:error, :unsupported_command} ->
        {invalid_command_result(command), state}
    end
  end

  defp do_apply_legacy(_context, {:create_index, name, extractor}, state) do
    if Map.has_key?(state.indexes, name) do
      {{:error, :index_exists}, state}
    else
      state = %{
        state
        | indexes: Map.put(state.indexes, name, extractor),
          index_entries: Map.put(state.index_entries, name, %{})
      }

      {:ok, state}
    end
  end

  defp do_apply_legacy(_context, {:restore_backup, %{version: 2} = backup}, state) do
    state = %{
      state
      | store: entries_to_map(Map.get(backup, :kv_data, [])),
        indexes: Map.get(backup, :indexes, %{})
    }

    {:ok, state |> rebuild_indexes() |> rebuild_statistics()}
  end

  defp do_apply_legacy(_context, {:restore_backup, entries}, state) when is_list(entries) do
    {:ok,
     state
     |> Map.put(:store, entries_to_map(entries))
     |> rebuild_indexes()
     |> rebuild_statistics()}
  end

  defp do_apply_legacy(context, {:put, key, value}, state) do
    do_apply_legacy(context, {:put, key, value, nil}, state)
  end

  defp do_apply_legacy(context, {:put, key, value, %{} = opts}, state) do
    expires_at =
      case Map.get(opts, :ttl) do
        nil -> nil
        ttl -> now_seconds(context) + ttl
      end

    previous = Catalog.get(state.current, key)
    old_value = decompress_record(previous)
    revision = state.revision + 1
    record = Record.next(value, revision, previous, expires_at, opts)

    state =
      state
      |> save_previous(key, previous)
      |> put_record(key, record)
      |> update_indexes(key, old_value, Compression.decompress(value))
      |> attach_to_lease(key, record.lease_id)
      |> Map.put(:revision, revision)

    result = %{
      revision: revision,
      prev_kv: if(Map.get(opts, :prev_kv, false), do: previous, else: nil)
    }

    {result, state}
  end

  defp do_apply_legacy(_context, {:put, key, value, expires_at}, state) do
    previous = Catalog.get(state.current, key)
    old_value = legacy_value(state, key)
    revision = state.revision + 1

    record = Record.next(value, revision, previous, expires_at)

    state =
      state
      |> save_previous(key, previous)
      |> put_record(key, record)
      |> update_indexes(key, old_value, Compression.decompress(value))
      |> Map.put(:revision, revision)

    {:ok, state}
  end

  defp do_apply_legacy(_context, {:delete, key, %{} = opts}, state) do
    previous = Catalog.get(state.current, key)
    old_value = legacy_value(state, key)

    if is_nil(old_value) do
      {%{revision: state.revision, prev_kv: nil}, state}
    else
      revision = state.revision + 1
      tombstone = Record.tombstone(key, revision, previous)

      state =
        state
        |> save_previous(key, previous)
        |> put_history(key, revision, tombstone)
        |> delete_key(key)
        |> update_indexes(key, old_value, nil)
        |> Map.put(:revision, revision)

      result = %{
        revision: revision,
        prev_kv: if(Map.get(opts, :prev_kv, false), do: previous, else: nil)
      }

      {result, state}
    end
  end

  defp do_apply_legacy(_context, {:delete, key}, state) do
    previous = Catalog.get(state.current, key)
    old_value = legacy_value(state, key)

    state =
      if is_nil(old_value) do
        state
      else
        revision = state.revision + 1

        state
        |> save_previous(key, previous)
        |> put_history(key, revision, Record.tombstone(key, revision, previous))
        |> delete_key(key)
        |> update_indexes(key, old_value, nil)
        |> Map.put(:revision, revision)
      end

    {:ok, state}
  end

  # Version zero replay must retain the exact pre-versioning behavior of these
  # commands. They intentionally mutate only the legacy store representation;
  # version one uses the coherent handlers below.
  defp do_apply_legacy(context, {:put_if, key, value, expires_at, expected}, state) do
    with {:ok, current_value, current_expires_at} <- fetch_legacy(state, key),
         false <- expired?(current_expires_at, now_seconds(context)),
         ^expected <- Compression.decompress(current_value) do
      old_value = Compression.decompress(current_value)

      state =
        state
        |> put_legacy(key, value, expires_at)
        |> update_indexes(key, old_value, Compression.decompress(value))

      {:ok, state}
    else
      {:error, reason} -> {{:error, reason}, state}
      true -> {{:error, :not_found}, state}
      _ -> {{:error, :condition_failed}, state}
    end
  end

  defp do_apply_legacy(context, {:delete_if, key, expected, _condition_fn}, state) do
    with {:ok, current_value, expires_at} <- fetch_legacy(state, key),
         false <- expired?(expires_at, now_seconds(context)),
         ^expected <- Compression.decompress(current_value) do
      old_value = Compression.decompress(current_value)

      state =
        state
        |> delete_stored(key)
        |> update_indexes(key, old_value, nil)

      {:ok, state}
    else
      {:error, reason} -> {{:error, reason}, state}
      true -> {{:error, :not_found}, state}
      _ -> {{:error, :condition_failed}, state}
    end
  end

  defp do_apply_legacy(context, {:touch, key, ttl_seconds}, state) do
    case fetch_legacy(state, key) do
      {:ok, value, _expires_at} ->
        {:ok, put_legacy(state, key, value, now_seconds(context) + ttl_seconds)}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp do_apply_legacy(context, :cleanup_expired, state) do
    now = now_seconds(context)

    {state, count} =
      Enum.reduce(Catalog.entries(state.store), {state, 0}, fn {key, stored}, {acc, count} ->
        case extract_value(stored) do
          {value, expires_at} when not is_nil(expires_at) ->
            if expired?(expires_at, now) do
              old_value = Compression.decompress(value)

              acc =
                acc
                |> delete_stored(key)
                |> update_indexes(key, old_value, nil)

              {acc, count + 1}
            else
              {acc, count}
            end

          _ ->
            {acc, count}
        end
      end)

    {{:ok, count}, state}
  end

  defp do_apply_legacy(_context, {:put_many, operations}, state) when is_list(operations) do
    case validate_put_many(operations) do
      :ok ->
        {results, state} =
          Enum.map_reduce(operations, state, fn operation, acc ->
            {key, value, expires_at} = normalize_put(operation)
            {{key, :ok}, put_legacy(acc, key, value, expires_at)}
          end)

        {{:ok, results}, rebuild_indexes(state)}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp do_apply_legacy(_context, {:delete_many, keys}, state) when is_list(keys) do
    cond do
      length(keys) > 500 ->
        {{:error, :batch_too_large}, state}

      Enum.all?(keys, &(is_binary(&1) and byte_size(&1) > 0)) ->
        {results, state} =
          Enum.map_reduce(keys, state, fn key, acc ->
            {{key, :ok}, delete_stored(acc, key)}
          end)

        {{:ok, results}, rebuild_indexes(state)}

      true ->
        {{:error, :invalid_key}, state}
    end
  end

  defp do_apply_legacy(context, {:touch_many, operations}, state) when is_list(operations) do
    cond do
      length(operations) > 500 ->
        {{:error, :batch_too_large}, state}

      Enum.all?(operations, &valid_touch?/1) ->
        now = now_seconds(context)

        {results, state} =
          Enum.map_reduce(operations, state, fn {key, ttl}, acc ->
            case fetch_legacy(acc, key) do
              {:ok, value, _expires_at} ->
                {{key, :ok}, put_legacy(acc, key, value, now + ttl)}

              {:error, _reason} ->
                {{key, {:error, :not_found}}, acc}
            end
          end)

        {{:ok, results}, state}

      true ->
        {{:error, :invalid_touch_operation}, state}
    end
  end

  defp do_apply_legacy(context, {:txn, spec}, state) when is_map(spec) do
    case txn_request_status(spec, state) do
      :disabled ->
        apply_txn_legacy(context, spec, state)

      {:hit, result} ->
        {{:ok, result}, state}

      :conflict ->
        {{:error, :idempotency_conflict}, state}

      {:miss, key, request_hash} ->
        {{:ok, %Result{} = result} = response, state} =
          apply_txn_legacy(context, spec, state)

        state = cache_txn_request(state, key, request_hash, result, context)
        {response, state}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp do_apply_legacy(_context, {:reindex, name}, state) do
    if Map.has_key?(state.indexes, name) do
      state = %{state | index_entries: Map.put(state.index_entries, name, %{})}

      state =
        Enum.reduce(Catalog.entries(state.store), state, fn {key, stored}, acc ->
          {value, _expires_at} = extract_value(stored)
          update_one_index(acc, name, key, Compression.decompress(value))
        end)

      {:ok, state}
    else
      {{:error, :not_found}, state}
    end
  end

  defp do_apply_legacy(context, command, state) do
    if legacy_dispatched_command?(command) do
      do_apply(context, command, state)
    else
      {:ok, state}
    end
  end

  defp visible_cas_record(state, key, now) do
    case Catalog.get(state.current, key) do
      %Record{} = record -> if record.version > 0 and not Record.expired?(record, now), do: record
      nil -> nil
    end
  end

  defp cas_result(succeeded, state, record) do
    %{
      succeeded: succeeded,
      revision: state.revision,
      current_kv: if(record, do: %{record | value: nil})
    }
  end

  defp do_apply(context, {:compare_and_swap, key, value, expected, opts}, state) do
    current = visible_cas_record(state, key, now_seconds(context))
    actual = if current, do: current.mod_revision, else: 0

    if actual == expected do
      case do_apply(context, {:put, key, value, opts}, state) do
        {{:error, _reason} = error, next} -> {error, next}
        {_result, next} -> {cas_result(true, next, Catalog.fetch!(next.current, key)), next}
      end
    else
      {cas_result(false, state, current), state}
    end
  end

  defp do_apply(context, {:put, key, value}, state) do
    do_apply(context, {:put, key, value, nil}, state)
  end

  defp do_apply(context, {:put, key, value, %{} = opts}, state) do
    case Map.get(opts, :lease) do
      nil ->
        do_apply_current_put(context, key, value, opts, state)

      id ->
        if Map.has_key?(state.leases, id),
          do: do_apply_current_put(context, key, value, opts, state),
          else: {{:error, :lease_not_found}, state}
    end
  end

  defp do_apply(_context, {:put, key, value, expires_at}, state) do
    previous = Catalog.get(state.current, key)
    old_value = legacy_value(state, key)
    revision = state.revision + 1

    record = Record.next(value, revision, previous, expires_at)

    state =
      state
      |> save_previous(key, previous)
      |> detach_from_all_leases(key)
      |> put_record(key, record)
      |> update_indexes(key, old_value, Compression.decompress(value))
      |> Map.put(:revision, revision)

    {:ok, state}
  end

  defp do_apply(_context, {:delete, key, %{} = opts}, state) do
    previous = Catalog.get(state.current, key)
    old_value = legacy_value(state, key)

    if is_nil(old_value) do
      {%{revision: state.revision, prev_kv: nil}, state}
    else
      revision = state.revision + 1
      tombstone = Record.tombstone(key, revision, previous)

      state =
        state
        |> save_previous(key, previous)
        |> put_history(key, revision, tombstone)
        |> detach_from_all_leases(key)
        |> delete_key(key)
        |> update_indexes(key, old_value, nil)
        |> Map.put(:revision, revision)

      result = %{
        revision: revision,
        prev_kv: if(Map.get(opts, :prev_kv, false), do: previous, else: nil)
      }

      {result, state}
    end
  end

  defp do_apply(_context, {:delete, key}, state) do
    previous = Catalog.get(state.current, key)
    old_value = legacy_value(state, key)

    state =
      if is_nil(old_value) do
        state
      else
        revision = state.revision + 1

        state
        |> save_previous(key, previous)
        |> put_history(key, revision, Record.tombstone(key, revision, previous))
        |> detach_from_all_leases(key)
        |> delete_key(key)
        |> update_indexes(key, old_value, nil)
        |> Map.put(:revision, revision)
      end

    {:ok, state}
  end

  defp do_apply(context, {:put_if, key, value, expires_at, expected}, state) do
    with {:ok, current_value, current_expires_at} <- fetch_legacy(state, key),
         false <- expired?(current_expires_at, now_seconds(context)),
         ^expected <- Compression.decompress(current_value) do
      {_result, state} = do_apply(context, {:put, key, value, expires_at}, state)
      {:ok, state}
    else
      {:error, reason} -> {{:error, reason}, state}
      true -> {{:error, :not_found}, state}
      _ -> {{:error, :condition_failed}, state}
    end
  end

  defp do_apply(context, {:delete_if, key, expected, _condition_fn}, state) do
    with {:ok, current_value, expires_at} <- fetch_legacy(state, key),
         false <- expired?(expires_at, now_seconds(context)),
         ^expected <- Compression.decompress(current_value) do
      state = delete_current_at_revision(state, key, state.revision + 1)
      {:ok, state}
    else
      {:error, reason} -> {{:error, reason}, state}
      true -> {{:error, :not_found}, state}
      _ -> {{:error, :condition_failed}, state}
    end
  end

  defp do_apply(context, {:touch, key, ttl_seconds}, state) do
    case fetch_legacy(state, key) do
      {:ok, value, _expires_at} ->
        revision = state.revision + 1
        expires_at = now_seconds(context) + ttl_seconds
        {:ok, touch_current_at_revision(state, key, value, expires_at, revision)}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp do_apply(context, :cleanup_expired, state) do
    now = now_seconds(context)

    expired_keys =
      Enum.flat_map(Catalog.entries(state.store), fn {key, stored} ->
        case extract_value(stored) do
          {_value, expires_at} when not is_nil(expires_at) ->
            if expired?(expires_at, now), do: [key], else: []

          _other ->
            []
        end
      end)

    revision = if expired_keys == [], do: state.revision, else: state.revision + 1

    state =
      Enum.reduce(expired_keys, state, fn key, acc ->
        delete_current_at_revision(acc, key, revision)
      end)

    {{:ok, length(expired_keys)}, state}
  end

  defp do_apply(_context, {:put_many, operations}, state) when is_list(operations) do
    case validate_put_many(operations) do
      :ok ->
        revision = if operations == [], do: state.revision, else: state.revision + 1

        {results, state} =
          Enum.map_reduce(operations, state, fn operation, acc ->
            {key, value, expires_at} = normalize_put(operation)
            state = put_current_at_revision(acc, key, value, expires_at, revision)
            {{key, :ok}, state}
          end)

        {{:ok, results}, state}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp do_apply(_context, {:delete_many, keys}, state) when is_list(keys) do
    cond do
      length(keys) > 500 ->
        {{:error, :batch_too_large}, state}

      Enum.all?(keys, &(is_binary(&1) and byte_size(&1) > 0)) ->
        mutating? = Enum.any?(keys, &Catalog.has_key?(state.store, &1))
        revision = if mutating?, do: state.revision + 1, else: state.revision

        {results, state} =
          Enum.map_reduce(keys, state, fn key, acc ->
            {{key, :ok}, delete_current_at_revision(acc, key, revision)}
          end)

        {{:ok, results}, state}

      true ->
        {{:error, :invalid_key}, state}
    end
  end

  defp do_apply(context, {:touch_many, operations}, state) when is_list(operations) do
    cond do
      length(operations) > 500 ->
        {{:error, :batch_too_large}, state}

      Enum.all?(operations, &valid_touch?/1) ->
        now = now_seconds(context)

        mutating? =
          Enum.any?(operations, fn {key, _ttl} -> Catalog.has_key?(state.store, key) end)

        revision = if mutating?, do: state.revision + 1, else: state.revision

        {results, state} =
          Enum.map_reduce(operations, state, fn {key, ttl}, acc ->
            case fetch_legacy(acc, key) do
              {:ok, value, _} ->
                state = touch_current_at_revision(acc, key, value, now + ttl, revision)
                {{key, :ok}, state}

              {:error, _} ->
                {{key, {:error, :not_found}}, acc}
            end
          end)

        {{:ok, results}, state}

      true ->
        {{:error, :invalid_touch_operation}, state}
    end
  end

  defp do_apply(_context, {:create_index, name, extractor}, state) do
    create_index(state, name, extractor, &Extractor.valid?/1)
  end

  defp do_apply(_context, {:drop_index, name}, state) do
    if Map.has_key?(state.indexes, name) do
      state = %{
        state
        | indexes: Map.delete(state.indexes, name),
          index_entries: Map.delete(state.index_entries, name)
      }

      {:ok, state}
    else
      {{:error, :not_found}, state}
    end
  end

  defp do_apply(_context, {:reindex, name}, state) do
    if Map.has_key?(state.indexes, name) do
      state = %{state | index_entries: Map.put(state.index_entries, name, %{})}

      state =
        state.store
        |> sorted_entries()
        |> Enum.reduce(state, fn {key, stored}, acc ->
          {value, _expires_at} = extract_value(stored)
          update_one_index(acc, name, key, Compression.decompress(value))
        end)

      bucket =
        state.index_entries
        |> Map.fetch!(name)
        |> Map.new(fn {value, keys} -> {value, Enum.sort(keys)} end)

      state = %{state | index_entries: Map.put(state.index_entries, name, bucket)}

      {:ok, state}
    else
      {{:error, :not_found}, state}
    end
  end

  defp do_apply(_context, {:restore_backup, %{version: 2} = backup}, state) do
    restore_current_backup(state, backup)
  end

  defp do_apply(_context, {:restore_backup, entries}, state) when is_list(entries) do
    restore_current_entries(state, entries)
  end

  defp do_apply(_context, :reconcile_legacy_state, state) do
    reconcile_legacy_state(state)
  end

  defp do_apply(context, {:get_many, keys}, state) when is_list(keys) do
    {{:ok, batch_get(state, keys, now_seconds(context))}, state}
  end

  defp do_apply(context, {:txn, spec}, state) do
    case txn_request_status(spec, state) do
      :disabled ->
        apply_txn(context, spec, state)

      {:hit, result} ->
        {{:ok, result}, state}

      :conflict ->
        {{:error, :idempotency_conflict}, state}

      {:miss, key, request_hash} ->
        case apply_txn(context, spec, state) do
          {{:ok, %Result{} = result} = response, state} ->
            state = cache_txn_request(state, key, request_hash, result, context)
            {response, state}

          {error, state} ->
            {error, state}
        end

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp do_apply(context, {:grant_lease, ttl, _opts}, state) do
    id = state.next_lease_id

    lease = %{
      id: id,
      ttl: ttl,
      expires_at: now_seconds(context) + ttl,
      granted_at: state.revision + 1,
      keys: []
    }

    state = %{
      state
      | leases: Map.put(state.leases, id, lease),
        next_lease_id: id + 1,
        revision: state.revision + 1
    }

    {{:ok, %{lease_id: id, ttl: ttl}}, state}
  end

  defp do_apply(context, {:keep_alive_lease, id, _opts}, state) do
    case Map.fetch(state.leases, id) do
      {:ok, lease} ->
        lease = %{lease | expires_at: now_seconds(context) + lease.ttl}
        {:ok, %{state | leases: Map.put(state.leases, id, lease)}}

      :error ->
        {{:error, :lease_not_found}, state}
    end
  end

  defp do_apply(_context, {:revoke_lease, id, _opts}, state) do
    case Map.fetch(state.leases, id) do
      {:ok, lease} ->
        revision = state.revision + 1

        {deleted, state} =
          Enum.reduce(lease.keys, {0, state}, fn key, {count, acc} ->
            case Catalog.get(acc.current, key) do
              %Record{version: version} = previous when version > 0 ->
                old_value = Compression.decompress(previous.value)

                acc =
                  acc
                  |> save_previous(key, previous)
                  |> put_history(key, revision, Record.tombstone(key, revision, previous))
                  |> delete_key(key)
                  |> update_indexes(key, old_value, nil)

                {count + 1, acc}

              _ ->
                {count, acc}
            end
          end)

        state = %{
          state
          | leases: Map.delete(state.leases, id),
            revision: revision
        }

        state = Enum.reduce(lease.keys, state, &mark_statistics_key(&2, &1))

        {{:ok, %{deleted_keys: deleted}}, state}

      :error ->
        {{:error, :lease_not_found}, state}
    end
  end

  defp do_apply(context, {:expire_lease, id}, state) do
    do_apply(context, {:revoke_lease, id, %{}}, state)
  end

  defp do_apply(_context, _command, state), do: {{:error, :unsupported_command}, state}

  defp do_apply_current_put(context, key, value, opts, state) do
    expires_at =
      case Map.get(opts, :ttl) do
        nil -> nil
        ttl -> now_seconds(context) + ttl
      end

    previous = Catalog.get(state.current, key)
    old_value = decompress_record(previous)
    revision = state.revision + 1
    record = Record.next(value, revision, previous, expires_at, opts)

    state =
      state
      |> save_previous(key, previous)
      |> detach_from_all_leases(key)
      |> put_record(key, record)
      |> update_indexes(key, old_value, Compression.decompress(value))
      |> attach_to_lease(key, record.lease_id)
      |> Map.put(:revision, revision)

    result = %{
      revision: revision,
      prev_kv: if(Map.get(opts, :prev_kv, false), do: previous, else: nil)
    }

    {result, state}
  end

  defp create_index(state, name, extractor, validator) do
    cond do
      not valid_index_name?(name) ->
        {{:error, :invalid_name}, state}

      not validator.(extractor) ->
        {{:error, :invalid_extractor}, state}

      Map.has_key?(state.indexes, name) ->
        {{:error, :index_exists}, state}

      true ->
        state = %{
          state
          | indexes: Map.put(state.indexes, name, extractor),
            index_entries: Map.put(state.index_entries, name, %{})
        }

        {:ok, state}
    end
  end

  defp restore_current_backup(state, backup) do
    restore_current_state(
      state,
      entries_to_map(Map.fetch!(backup, :kv_data)),
      Map.fetch!(backup, :indexes)
    )
  end

  defp restore_current_entries(state, entries) do
    restore_current_state(state, entries_to_map(entries), state.indexes)
  end

  defp restore_current_state(state, store, indexes) do
    revision = state.revision + 1

    current =
      Map.new(store, fn {key, stored} ->
        {value, expires_at} = extract_value(stored)
        {key, Record.next(value, revision, nil, expires_at)}
      end)

    state = %{
      state
      | store: store,
        current: current,
        history: %{},
        leases: %{},
        indexes: indexes,
        index_entries: %{},
        requests: %{},
        revision: revision,
        compact_revision: revision - 1,
        next_lease_id: 1
    }

    {:ok,
     state |> rebuild_listing_indexes() |> rebuild_indexes_deterministic() |> rebuild_statistics()}
  end

  # Admission checks the whole projection once, then finalize_statistics checks
  # changed keys. Pin the immutable roots only after both checks, independently
  # of Mirror retention. Snapshots never carry this derived cache.
  defp remember_checked_projection({result, state}, command) do
    if incremental_command?(command) and Catalog.size(state.store) > 0 and
         map_size(state.leases) == 0 and map_size(state.indexes) == 0 and
         :gb_trees.is_empty(state.statistics.conflicts) do
      statistics = Map.put(state.statistics, :checked_projection, {state.store, state.current})
      {result, %{state | statistics: statistics}}
    else
      {result, state}
    end
  end

  defp ensure_current_representation({:drop_index, name}, state) do
    if name in legacy_indexes(state),
      do: :ok,
      else: ensure_current_representation(:ordinary_command, state)
  end

  defp ensure_current_representation(:reconcile_legacy_state, state) do
    case legacy_indexes(state) do
      [] -> :ok
      indexes -> {:error, {:legacy_indexes_require_migration, indexes}}
    end
  end

  defp ensure_current_representation(_command, %{
         representation: :current,
         store: store,
         current: current,
         leases: leases,
         indexes: indexes,
         statistics: %{checked_projection: {store, current}, conflicts: {0, nil}}
       })
       when map_size(leases) == 0 and map_size(indexes) == 0,
       do: :ok

  defp ensure_current_representation(_command, state) do
    case legacy_indexes(state) do
      [] ->
        status = representation_conflict_status(state)

        if state.representation == :current and status.count == 0 do
          :ok
        else
          {:error, {:legacy_state_requires_reconciliation, status}}
        end

      indexes ->
        {:error, {:legacy_indexes_require_migration, indexes}}
    end
  end

  defp reconcile_legacy_state(state) do
    %{count: count} = representation_conflict_status(state)
    revision = if count == 0, do: state.revision, else: state.revision + 1

    state =
      state.store
      |> sorted_entries()
      |> Enum.reduce(state, fn {key, stored}, acc ->
        {value, expires_at} = extract_value(stored)
        previous = Catalog.get(acc.current, key)

        record =
          cond do
            not current_projection_matches?(previous, value, expires_at) ->
              Record.next(value, revision, previous, expires_at)

            valid_record_lease?(previous, state.leases) ->
              previous

            true ->
              %{previous | lease_id: nil, mod_revision: revision}
          end

        if record == previous do
          acc
        else
          acc
          |> save_previous_before_revision(key, previous, revision)
          |> put_record(key, record)
        end
      end)

    state =
      state.current
      |> sorted_entries()
      |> Enum.reduce(state, fn {key, previous}, acc ->
        if Catalog.has_key?(state.store, key) do
          acc
        else
          acc
          |> save_previous_before_revision(key, previous, revision)
          |> put_history(key, revision, Record.tombstone(key, revision, previous))
          |> delete_key(key)
        end
      end)

    state =
      state
      |> Map.put(:revision, revision)
      |> Map.put(:representation, :current)
      |> rebuild_listing_indexes()
      |> rebuild_lease_memberships()
      |> rebuild_indexes_deterministic()
      |> rebuild_statistics()

    {{:ok, %{reconciled: count, revision: revision}}, state}
  end

  defp representation_conflict_status(state) do
    {count, sample} =
      reduce_representation_keys(state, {0, []}, fn key, acc ->
        if representation_key_consistent?(state, key),
          do: acc,
          else: add_representation_conflict(acc, key)
      end)

    %{
      count: count,
      sample: Enum.sort(sample),
      representation: state.representation,
      required: state.representation != :current or count > 0
    }
  end

  # Walk the union without copying every live key into a set. Only an
  # orphan referenced by several leases can still need deduplication.
  defp reduce_representation_keys(state, initial, visit) do
    acc = reduce_table_keys(state, initial, visit)

    state.leases
    |> Stream.flat_map(fn {_id, lease} -> lease.keys end)
    |> Stream.reject(&(Catalog.has_key?(state.store, &1) or Catalog.has_key?(state.current, &1)))
    |> Stream.uniq()
    |> Enum.reduce(acc, visit)
  end

  # Both catalog projections share the same key set. Walk that root once
  # without reading any row values until the consistency check below.
  defp reduce_table_keys(
         %{current: %Catalog{tree: root}, store: %Catalog{tree: root}},
         initial,
         visit
       ) do
    root
    |> :gb_trees.iterator()
    |> Stream.unfold(fn cursor ->
      case :gb_trees.next(cursor) do
        :none -> nil
        {key, _, rest} -> {key, rest}
      end
    end)
    |> Enum.reduce(initial, visit)
  end

  defp reduce_table_keys(state, initial, visit) do
    acc = :maps.fold(fn key, _, acc -> visit.(key, acc) end, initial, state.store)

    :maps.fold(
      fn key, _, acc ->
        if Map.has_key?(state.store, key), do: acc, else: visit.(key, acc)
      end,
      acc,
      state.current
    )
  end

  # Statistics are derived at ingress and updated for changed keys at command
  # completion. Normal status reads never validate or serialize the store.
  defp rebuild_statistics(state) do
    conflicts =
      reduce_representation_keys(state, :gb_trees.empty(), fn key, conflicts ->
        if representation_key_consistent?(state, key),
          do: conflicts,
          else: :gb_trees.enter(key, true, conflicts)
      end)

    install_statistics(state, conflicts)
  end

  defp install_statistics(state, conflicts) do
    memory =
      Catalog.fold(fn key, stored, size -> size + stored_size(key, stored) end, 6, state.store)

    %{state | statistics: %{memory: memory, conflicts: conflicts, changes: %{}}}
  end

  defp finalize_statistics(state) do
    conflicts =
      Enum.reduce(state.statistics.changes, state.statistics.conflicts, fn {key, true},
                                                                           conflicts ->
        present? =
          Catalog.has_key?(state.store, key) or Catalog.has_key?(state.current, key) or
            Enum.any?(state.leases, fn {_id, lease} -> key in lease.keys end)

        if present? and not representation_key_consistent?(state, key),
          do: :gb_trees.enter(key, true, conflicts),
          else: :gb_trees.delete_any(key, conflicts)
      end)

    # Legacy and compatibility commands also finalize here, without admission.
    statistics = Map.delete(state.statistics, :checked_projection)
    %{state | statistics: %{statistics | conflicts: conflicts, changes: %{}}}
  end

  defp mark_statistics_key(state, key) do
    statistics = state.statistics
    %{state | statistics: %{statistics | changes: Map.put(statistics.changes, key, true)}}
  end

  defp statistics_conflict_sample(conflicts) do
    conflicts
    |> :gb_trees.iterator()
    |> take_statistics_conflicts(@representation_conflict_sample_size, [])
  end

  defp take_statistics_conflicts(_iterator, 0, acc), do: Enum.reverse(acc)

  defp take_statistics_conflicts(iterator, remaining, acc) do
    case :gb_trees.next(iterator) do
      :none -> Enum.reverse(acc)
      {key, true, iterator} -> take_statistics_conflicts(iterator, remaining - 1, [key | acc])
    end
  end

  defp current_projection_matches?(%Record{} = record, value, expires_at) do
    record.value === value and record.expires_at === expires_at
  end

  defp current_projection_matches?(_record, _value, _expires_at), do: false

  defp representation_key_consistent?(
         %{
           current: %Catalog{tree: root} = current,
           store: %Catalog{tree: root, overrides: overrides},
           leases: leases
         },
         key
       ) do
    with %Record{} = record <- Catalog.get(current, key),
         true <- lease_membership_consistent?(leases, key, record.lease_id) do
      case Map.fetch(overrides, key) do
        :error ->
          true

        {:ok, stored} ->
          {value, expires_at} = extract_value(stored)
          current_projection_matches?(record, value, expires_at)
      end
    else
      _other -> false
    end
  end

  defp representation_key_consistent?(state, key) do
    with {:ok, stored} <- Map.fetch(state.store, key),
         {:ok, %Record{} = record} <- Map.fetch(state.current, key),
         {value, expires_at} = extract_value(stored),
         true <- current_projection_matches?(record, value, expires_at),
         true <- lease_membership_consistent?(state.leases, key, record.lease_id) do
      true
    else
      _other -> false
    end
  end

  # An unleased key must be absent from every lease. Avoid building and
  # sorting a temporary membership list for each row during admission.
  defp lease_membership_consistent?(leases, key, nil) do
    :maps.fold(fn _, lease, ok -> ok and key not in lease.keys end, true, leases)
  end

  defp lease_membership_consistent?(leases, key, expected_lease_id) do
    memberships =
      leases
      |> Enum.flat_map(fn {id, lease} -> if key in lease.keys, do: [id], else: [] end)
      |> Enum.sort()

    Map.has_key?(leases, expected_lease_id) and memberships == [expected_lease_id]
  end

  defp valid_record_lease?(%Record{lease_id: nil}, _leases), do: true

  defp valid_record_lease?(%Record{lease_id: id}, leases), do: Map.has_key?(leases, id)

  defp add_representation_conflict({count, sample}, key) do
    sample =
      if length(sample) < @representation_conflict_sample_size do
        [key | sample]
      else
        largest = Enum.max(sample)
        if key < largest, do: [key | List.delete(sample, largest)], else: sample
      end

    {count + 1, sample}
  end

  defp normalize_current_command({:put, key, value, %{ttl: :infinity} = opts}) do
    {:put, key, value, %{opts | ttl: nil}}
  end

  defp normalize_current_command({:txn, spec}) do
    spec =
      spec
      |> normalize_txn_branch(:success)
      |> normalize_txn_branch(:failure)

    {:txn, spec}
  end

  defp normalize_current_command({:compare_and_swap, _, _, _, _} = command),
    do: CommandSchema.normalize_emission(command)

  defp normalize_current_command(command), do: command

  defp normalize_txn_branch(spec, branch) do
    if Map.has_key?(spec, branch) do
      Map.update!(
        spec,
        branch,
        &Enum.map(&1, fn operation -> normalize_txn_operation(operation) end)
      )
    else
      spec
    end
  end

  defp normalize_txn_operation({:put, key, value, %{ttl: :infinity} = opts}),
    do: {:put, key, value, %{opts | ttl: nil}}

  defp normalize_txn_operation(operation), do: operation

  defp invalid_command_result({:create_index, name, _extractor})
       when not is_binary(name) or byte_size(name) == 0,
       do: {:error, :invalid_name}

  defp invalid_command_result({:create_index, _name, _extractor}),
    do: {:error, :invalid_extractor}

  defp invalid_command_result({:restore_backup, %{version: 2, indexes: indexes}})
       when is_map(indexes) do
    case Enum.find(indexes, fn {name, extractor} ->
           not valid_index_name?(name) or not Extractor.valid?(extractor)
         end) do
      {name, _extractor} -> {:error, {:invalid_index_extractor, name}}
      nil -> {:error, :unsupported_command}
    end
  end

  defp invalid_command_result({:put_many, operations}) when is_list(operations) do
    case validate_put_many(operations) do
      {:error, reason} -> {:error, reason}
      :ok -> {:error, :unsupported_command}
    end
  end

  defp invalid_command_result({:delete_many, keys}) when is_list(keys) do
    cond do
      length(keys) > 500 -> {:error, :batch_too_large}
      not Enum.all?(keys, &(is_binary(&1) and byte_size(&1) > 0)) -> {:error, :invalid_key}
      true -> {:error, :unsupported_command}
    end
  end

  defp invalid_command_result({:touch_many, operations}) when is_list(operations) do
    cond do
      length(operations) > 500 -> {:error, :batch_too_large}
      not Enum.all?(operations, &valid_touch?/1) -> {:error, :invalid_touch_operation}
      true -> {:error, :unsupported_command}
    end
  end

  defp invalid_command_result(_command), do: {:error, :unsupported_command}

  defp legacy_dispatched_command?({:drop_index, _name}), do: true
  defp legacy_dispatched_command?({:get_many, keys}) when is_list(keys), do: true
  defp legacy_dispatched_command?({:grant_lease, _ttl, _opts}), do: true
  defp legacy_dispatched_command?({:keep_alive_lease, _id, _opts}), do: true
  defp legacy_dispatched_command?({:revoke_lease, _id, _opts}), do: true
  defp legacy_dispatched_command?({:expire_lease, _id}), do: true
  defp legacy_dispatched_command?(_command), do: false

  defp apply_txn(context, spec, state) do
    now = now_seconds(context)
    success? = Enum.all?(Map.get(spec, :compare, []), &eval_compare(&1, state, now))
    operations = if success?, do: Map.get(spec, :success, []), else: Map.get(spec, :failure, [])

    case validate_txn_leases(operations, state.leases) do
      :ok ->
        mutating? = Enum.any?(operations, &mutating_op?/1)
        revision = if mutating?, do: state.revision + 1, else: state.revision

        {responses, state} =
          Enum.map_reduce(operations, state, fn operation, acc ->
            execute_txn(operation, acc, revision, context)
          end)

        state = if mutating?, do: %{state | revision: revision}, else: state
        result = %Result{succeeded: success?, revision: revision, responses: responses}
        {{:ok, result}, state}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp validate_txn_leases(operations, leases) do
    case Enum.find_value(operations, fn
           {:put, _key, _value, %{lease: id}} when not is_nil(id) ->
             if Map.has_key?(leases, id), do: nil, else: id

           _operation ->
             nil
         end) do
      nil -> :ok
      _missing_id -> {:error, :lease_not_found}
    end
  end

  defp apply_txn_legacy(context, spec, state) do
    now = now_seconds(context)
    success? = Enum.all?(Map.get(spec, :compare, []), &eval_compare(&1, state, now))
    operations = if success?, do: Map.get(spec, :success, []), else: Map.get(spec, :failure, [])
    mutating? = Enum.any?(operations, &mutating_op?/1)
    revision = if mutating?, do: state.revision + 1, else: state.revision

    {responses, state} =
      Enum.map_reduce(operations, state, fn operation, acc ->
        execute_txn_legacy(operation, acc, revision, context)
      end)

    state = if mutating?, do: %{state | revision: revision}, else: state
    result = %Result{succeeded: success?, revision: revision, responses: responses}
    {{:ok, result}, state}
  end

  @spec query(term(), State.t(), query_context()) :: term()
  def query(query, %State{} = state, context) do
    now = query_now_seconds(context)
    do_query(query, state, now)
  end

  defp do_query({:get, key}, state, now) do
    case fetch_legacy(state, key) do
      {:ok, value, expires_at} ->
        if expired?(expires_at, now), do: {:error, :not_found}, else: {:ok, value}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_query({:get_with_ttl, key}, state, now) do
    case fetch_legacy(state, key) do
      {:ok, value, expires_at} ->
        if expired?(expires_at, now) do
          {:error, :not_found}
        else
          ttl = if expires_at, do: max(0, expires_at - now), else: nil
          {:ok, {value, ttl}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_query(:get_all, state, now) do
    values =
      Enum.reduce(Catalog.entries(state.store), %{}, fn {key, stored}, acc ->
        {value, expires_at} = extract_value(stored)
        if expired?(expires_at, now), do: acc, else: Map.put(acc, key, value)
      end)

    {:ok, values}
  end

  defp do_query(:get_all_with_ttl, state, now) do
    values =
      Enum.reduce(Catalog.entries(state.store), %{}, fn {key, stored}, acc ->
        {value, expires_at} = extract_value(stored)

        if expired?(expires_at, now) do
          acc
        else
          ttl = if expires_at, do: max(0, expires_at - now), else: nil
          Map.put(acc, key, %{value: value, ttl: ttl})
        end
      end)

    {:ok, values}
  end

  defp do_query({:ttl, key}, state, now) do
    case fetch_legacy(state, key) do
      {:ok, _value, expires_at} ->
        cond do
          expired?(expires_at, now) -> {:error, :not_found}
          expires_at -> {:ok, max(0, expires_at - now)}
          true -> {:ok, nil}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_query({:get_many, keys}, state, now) when is_list(keys) do
    {:ok, Map.new(batch_get(state, keys, now))}
  end

  defp do_query({:prefix_scan, prefix}, state, now) when is_binary(prefix) do
    values =
      state.store
      |> matching_entries({:prefix, prefix})
      |> Enum.reduce([], fn {key, stored}, acc ->
        {value, expires_at} = extract_value(stored)
        if expired?(expires_at, now), do: acc, else: [{key, value} | acc]
      end)

    {:ok, values}
  end

  defp do_query(:stats, state, _now) do
    legacy_indexes = legacy_indexes(state)
    conflict_count = :gb_trees.size(state.statistics.conflicts)

    {:ok,
     %{
       size: Catalog.size(state.store),
       memory: state.statistics.memory,
       legacy_indexes: legacy_indexes,
       legacy_state_conflict_count: conflict_count,
       legacy_state_conflicts: statistics_conflict_sample(state.statistics.conflicts),
       legacy_state_representation: state.representation,
       legacy_state_reconciliation_required:
         state.representation != :current or conflict_count > 0
     }}
  end

  defp do_query(:backup_snapshot, state, _now) do
    {:ok,
     %{
       version: 2,
       kv_data: Catalog.to_list(state.store),
       indexes: state.indexes
     }}
  end

  defp do_query({:index_lookup, name, value}, state, _now) do
    if Map.has_key?(state.indexes, name) do
      {:ok, Enum.sort(get_in(state.index_entries, [name, value]) || [])}
    else
      {:ok, {:error, :not_found}}
    end
  end

  defp do_query(:list_indexes, state, _now), do: {:ok, state.indexes |> Map.keys() |> Enum.sort()}

  defp do_query({:get_index_extractor, name}, state, _now) do
    case Map.fetch(state.indexes, name) do
      {:ok, extractor} -> {:ok, extractor}
      :error -> {:ok, {:error, :not_found}}
    end
  end

  defp do_query({:get_record, key}, state, now) do
    case Catalog.get(state.current, key) do
      %Record{} = record ->
        if Record.expired?(record, now), do: {:error, :not_found}, else: {:ok, record}

      _ ->
        {:error, :not_found}
    end
  end

  defp do_query({:get, key, revision: revision}, state, _now) do
    if revision <= state.compact_revision do
      {:error, {:compacted, state.compact_revision}}
    else
      case Catalog.get(state.current, key) do
        %Record{mod_revision: mod_revision} = record when mod_revision <= revision ->
          if Record.tombstone?(record), do: {:error, :not_found}, else: {:ok, record.value}

        _ ->
          find_record_at_revision(state, key, revision)
      end
    end
  end

  defp do_query(:get_revision, state, _now), do: {:ok, state.revision}

  defp do_query({:txn_result, idempotency_key}, state, _now) do
    case Map.fetch(state.requests, idempotency_key) do
      {:ok, %{result: result}} -> {:ok, result}
      :error -> {:error, :not_found}
    end
  end

  defp do_query({:history, key, opts}, state, _now) do
    from_revision = Keyword.get(opts, :from_revision, 0)
    to_revision = Keyword.get(opts, :to_revision, state.revision)
    limit = Keyword.get(opts, :limit, 100)

    if from_revision <= state.compact_revision do
      {:error, {:compacted, state.compact_revision}}
    else
      history =
        state.history
        |> Enum.filter(fn {{entry_key, revision}, _record} ->
          entry_key == key and revision >= from_revision and revision <= to_revision
        end)
        |> Enum.map(fn {_key, record} -> record end)

      current =
        case Catalog.get(state.current, key) do
          %Record{mod_revision: revision} = record
          when revision >= from_revision and revision <= to_revision ->
            [record]

          _ ->
            []
        end

      records =
        (history ++ current)
        |> Enum.uniq_by(& &1.mod_revision)
        |> Enum.sort_by(& &1.mod_revision)
        |> Enum.take(limit)

      {:ok, records}
    end
  end

  defp do_query({:list, _selector, %{order: order}}, _state, _now)
       when order not in [:asc, :desc],
       do: {:error, :invalid_order}

  defp do_query({:list, selector, opts}, state, now) do
    limit = Map.get(opts, :limit, 1000)
    keys_only = Map.get(opts, :keys_only, false)
    revision = Map.get(opts, :revision)
    order = Map.get(opts, :order, :asc)

    if revision != nil and revision <= state.compact_revision do
      {:error, {:compacted, state.compact_revision}}
    else
      entries =
        state
        |> list_entries(selector, order, revision, now, limit + 1)

      has_more = length(entries) > limit
      entries = Enum.take(entries, limit)

      records =
        Enum.map(entries, fn {key, record} ->
          record = if keys_only, do: %{record | value: nil}, else: record
          Map.put(record, :key, key)
        end)

      last_key = if entries == [], do: nil, else: entries |> List.last() |> elem(0)
      {:ok, records, %{has_more: has_more, last_key: last_key}}
    end
  end

  defp do_query({:lease_info, id}, state, now) do
    case Map.fetch(state.leases, id) do
      {:ok, lease} -> {:ok, Map.put(lease, :remaining, max(0, lease.expires_at - now))}
      :error -> {:error, :lease_not_found}
    end
  end

  defp do_query(:list_leases, state, now) do
    leases =
      Enum.map(state.leases, fn {_id, lease} ->
        Map.put(lease, :remaining, max(0, lease.expires_at - now))
      end)

    {:ok, leases}
  end

  defp do_query(_query, _state, _now), do: {:error, :unknown_query}

  @spec snapshot(State.t()) :: {:ok, map()} | {:error, term()}
  def snapshot(%State{} = state) do
    with :ok <- validate_snapshot_state(state), do: {:ok, snapshot_fields(state)}
  end

  @doc false
  def stream_snapshot(%State{current: %Catalog{}} = state, encode) do
    case SnapshotValidator.stream_validator(state) do
      {:ok, check} -> {:ok, encode.(snapshot_fields(state), check)}
      {:error, reason} -> {:error, {:invalid_snapshot, reason}}
    end
  end

  defp snapshot_fields(state) do
    %{
      __concord_snapshot_version__: @snapshot_version,
      state: Map.drop(state, @derived_state_fields)
    }
  end

  # Only the adapter's verified streaming decoder can supply local readers.
  # Serialized tables must never be interpreted as live catalog handles.
  @doc false
  def restore_catalog(%{
        __concord_snapshot_version__: @snapshot_version,
        state: %State{representation: :current, store: %Catalog{}, current: %Catalog{}} = state
      }) do
    state |> normalize_restored_state() |> validate_and_rebuild()
  end

  def restore_catalog(_), do: {:error, :invalid_snapshot}

  @spec restore(term()) :: {:ok, State.t()} | {:error, term()}
  def restore(%{__concord_snapshot_version__: @snapshot_version, state: %State{} = state}) do
    state = normalize_restored_state(state)
    restore_external(state)
  end

  def restore(%{__concord_snapshot_version__: @snapshot_version}),
    do: {:error, :invalid_snapshot}

  def restore(%{__concord_snapshot_version__: version}),
    do: {:error, {:unsupported_snapshot_version, version}}

  def restore({:concord_kv, data}) when is_map(data) do
    restore_legacy_state(data)
  end

  def restore(entries) when is_list(entries) do
    with {:ok, store} <- entries_to_map_checked(entries),
         state = %{init() | store: store, representation: :legacy},
         :ok <- external_tables(state),
         :ok <- validate_legacy_v4_state(state) do
      {:ok, rebuild_derived_state(state)}
    else
      {:error, {:invalid_snapshot, _reason}} = error -> error
      {:error, reason} -> {:error, {:invalid_snapshot, reason}}
    end
  end

  def restore(%State{} = state) do
    state = normalize_restored_state(state)
    restore_external(state)
  end

  def restore(data) when is_map(data) do
    if complete_plain_state_map?(data) do
      representation = Map.get(data, :representation, :legacy)
      state = struct(State, Map.put(data, :representation, representation))
      restore_external(state)
    else
      {:error, :invalid_snapshot}
    end
  rescue
    _error -> {:error, :invalid_snapshot}
  end

  def restore(_snapshot), do: {:error, :invalid_snapshot}

  defp restore_external(state) do
    with :ok <- external_tables(state), do: validate_and_rebuild(state)
  end

  defp external_tables(%{store: %Catalog{}}), do: {:error, :invalid_snapshot}
  defp external_tables(%{current: %Catalog{}}), do: {:error, :invalid_snapshot}
  defp external_tables(_), do: :ok

  # Strict validation has already proved exact store/current agreement
  # and both directions of lease membership. Never trust persisted caches
  # or take this shortcut for an import validated under legacy rules.
  defp validate_and_rebuild(state) do
    with :ok <- validate_snapshot_state(state) do
      state = rebuild_listing_indexes(state)

      case state.representation do
        :current -> {:ok, install_statistics(state, :gb_trees.empty())}
        :legacy -> {:ok, rebuild_statistics(state)}
      end
    end
  end

  defp validate_v4_state(state) do
    case SnapshotValidator.validate_v4(state) do
      :ok -> :ok
      {:error, reason} -> {:error, {:invalid_snapshot, reason}}
    end
  end

  defp validate_snapshot_state(%State{representation: :current} = state),
    do: validate_v4_state(state)

  defp validate_snapshot_state(%State{representation: :legacy} = state),
    do: validate_legacy_v4_state(state)

  defp validate_snapshot_state(_state),
    do: {:error, {:invalid_snapshot, :invalid_state_representation}}

  defp normalize_restored_state(state) do
    state
    |> Map.from_struct()
    |> Map.put_new(:representation, :legacy)
    |> then(&struct(State, &1))
  end

  defp validate_legacy_v4_state(state) do
    case SnapshotValidator.validate_legacy_v4(state) do
      :ok -> :ok
      {:error, reason} -> {:error, {:invalid_snapshot, reason}}
    end
  end

  defp restore_legacy_state(data) do
    with :ok <- validate_legacy_snapshot_identity(data),
         {:ok, store} <-
           entries_to_map_checked(Map.get(data, :__kv_data__, Map.get(data, :store, %{}))),
         {:ok, current} <-
           entries_to_map_checked(Map.get(data, :__current_data__, Map.get(data, :current, %{}))),
         {:ok, history} <-
           entries_to_map_checked(Map.get(data, :__history_data__, Map.get(data, :history, %{}))),
         {:ok, leases} <-
           entries_to_map_checked(Map.get(data, :__lease_data__, Map.get(data, :leases, %{}))),
         {:ok, index_entries} <-
           normalize_index_entries_checked(
             Map.get(data, :__index_ets__, Map.get(data, :index_entries, %{}))
           ),
         {:ok, indexes} <- ensure_map(Map.get(data, :indexes, %{}), :invalid_indexes),
         {:ok, requests} <-
           entries_to_map_checked(Map.get(data, :requests, %{})),
         state <-
           data
           |> normalize_state_map()
           |> Map.merge(%{
             store: store,
             current: current,
             history: history,
             leases: normalize_legacy_leases(leases, Map.get(data, :revision, 0)),
             indexes: indexes,
             index_entries: index_entries,
             requests: requests,
             representation: Map.get(data, :representation, :legacy)
           })
           |> then(&struct(State, &1)),
         :ok <- external_tables(state),
         :ok <- validate_legacy_v4_state(state) do
      {:ok, rebuild_derived_state(state)}
    else
      {:error, {:invalid_snapshot, _reason}} = error -> error
      {:error, reason} -> {:error, {:invalid_snapshot, reason}}
    end
  rescue
    _error -> {:error, :invalid_snapshot}
  catch
    _kind, _reason -> {:error, :invalid_snapshot}
  end

  defp validate_legacy_snapshot_identity(%{__snapshot_version__: 3}), do: :ok

  defp validate_legacy_snapshot_identity(%{__snapshot_version__: _version}),
    do: {:error, :unsupported_legacy_snapshot_version}

  defp validate_legacy_snapshot_identity(data) do
    recognizable_keys = [
      :store,
      :current,
      :history,
      :leases,
      :indexes,
      :index_entries,
      :requests,
      :command_count,
      :revision,
      :compact_revision,
      :next_lease_id,
      :__kv_data__,
      :__current_data__,
      :__history_data__,
      :__lease_data__,
      :__index_ets__
    ]

    if Enum.any?(recognizable_keys, &Map.has_key?(data, &1)) do
      :ok
    else
      {:error, :unrecognized_legacy_snapshot}
    end
  end

  defp complete_plain_state_map?(data) do
    fields = Map.keys(Map.drop(Map.from_struct(%State{}), @derived_state_fields))
    keys = Map.keys(Map.drop(data, @derived_state_fields))
    legacy_fields = List.delete(fields, :representation)

    (length(keys) == length(fields) and Enum.all?(fields, &Map.has_key?(data, &1))) or
      (length(keys) == length(legacy_fields) and
         Enum.all?(legacy_fields, &Map.has_key?(data, &1)))
  end

  defp normalize_legacy_leases(leases, revision) do
    granted_at = if is_integer(revision) and revision > 0, do: 1, else: 0

    Map.new(leases, fn
      {id, lease} when is_map(lease) -> {id, Map.put_new(lease, :granted_at, granted_at)}
      entry -> entry
    end)
  end

  defp ensure_map(value, _reason) when is_map(value), do: {:ok, value}
  defp ensure_map(_value, reason), do: {:error, reason}

  defp entries_to_map_checked(entries) when is_map(entries), do: {:ok, entries}

  defp entries_to_map_checked(entries) when is_list(entries) do
    Enum.reduce_while(entries, {:ok, %{}}, fn
      {key, value}, {:ok, acc} -> {:cont, {:ok, Map.put(acc, key, value)}}
      _entry, _acc -> {:halt, {:error, :invalid_entries}}
    end)
  end

  defp entries_to_map_checked(_entries), do: {:error, :invalid_entries}

  defp normalize_index_entries_checked(entries) do
    with {:ok, entries} <- entries_to_map_checked(entries) do
      Enum.reduce_while(entries, {:ok, %{}}, fn {name, bucket}, {:ok, acc} ->
        case entries_to_map_checked(bucket) do
          {:ok, bucket} -> {:cont, {:ok, Map.put(acc, name, bucket)}}
          {:error, _reason} -> {:halt, {:error, :invalid_index_entries}}
        end
      end)
    end
  end

  @doc false
  def from_legacy_tables(%State{} = state, tables) when is_map(tables) do
    state = %{
      state
      | store: entries_to_map(Map.get(tables, :store, state.store)),
        current: entries_to_map(Map.get(tables, :current, state.current)),
        history: entries_to_map(Map.get(tables, :history, state.history)),
        leases: entries_to_map(Map.get(tables, :leases, state.leases)),
        index_entries:
          normalize_index_entries(Map.get(tables, :index_entries, state.index_entries)),
        representation: :legacy
    }

    rebuild_derived_state(state)
  end

  defp rebuild_derived_state(state),
    do: state |> rebuild_listing_indexes() |> rebuild_statistics()

  # Catalog projections already share their listing tree. Map-based snapshots
  # rebuild this derived index once at ingress.
  defp rebuild_listing_indexes(state) do
    history_keys =
      state.history
      |> Enum.group_by(fn {{key, _revision}, _record} -> key end, fn
        {{_key, revision}, _record} -> {-revision, true}
      end)
      |> Enum.map(fn {key, revisions} -> {key, :gb_trees.from_orddict(Enum.sort(revisions))} end)
      |> Enum.sort()

    %{
      state
      | current_keys: Catalog.listing_tree(state.current),
        history_keys: :gb_trees.from_orddict(history_keys)
    }
  end

  defp normalize_state_map(data) do
    defaults = Map.from_struct(%State{})

    data
    |> Map.take(Map.keys(defaults))
    |> then(&Map.merge(defaults, &1))
  end

  defp normalize_index_entries(index_entries) when is_map(index_entries) do
    Enum.reduce_while(index_entries, %{}, fn
      {name, entries}, acc when is_map(entries) ->
        {:cont, Map.put(acc, name, entries)}

      {name, entries}, acc when is_list(entries) ->
        try do
          {:cont, Map.put(acc, name, Map.new(entries))}
        rescue
          _error -> {:halt, :invalid_index_entries}
        end

      _entry, _acc ->
        {:halt, :invalid_index_entries}
    end)
  end

  defp normalize_index_entries(index_entries) when is_list(index_entries) do
    index_entries |> Map.new() |> normalize_index_entries()
  rescue
    _error -> :invalid_index_entries
  end

  defp normalize_index_entries(_index_entries), do: :invalid_index_entries

  defp valid_index_name?(name) do
    is_binary(name) and byte_size(name) > 0 and byte_size(name) <= 255 and String.valid?(name)
  end

  defp legacy_indexes(state) do
    state.indexes
    |> Enum.reject(fn {name, extractor} ->
      valid_index_name?(name) and Extractor.valid?(extractor)
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp entries_to_map(entries) when is_map(entries), do: entries
  defp entries_to_map(entries) when is_list(entries), do: Map.new(entries)
  defp entries_to_map(_entries), do: %{}

  defp now_seconds(%Context{timestamp_ms: timestamp_ms}), do: div(timestamp_ms, 1000)
  defp query_now_seconds(%Context{} = context), do: now_seconds(context)

  defp query_now_seconds(%{timestamp_ms: timestamp_ms})
       when is_integer(timestamp_ms) and timestamp_ms >= 0,
       do: div(timestamp_ms, 1000)

  defp query_now_seconds(timestamp_ms) when is_integer(timestamp_ms) and timestamp_ms >= 0,
    do: div(timestamp_ms, 1000)

  defp extract_value(%Record{} = record), do: {record.value, record.expires_at}
  defp extract_value(%{value: value, expires_at: expires_at}), do: {value, expires_at}
  defp extract_value({value, expires_at}) when is_integer(expires_at), do: {value, expires_at}
  defp extract_value(value), do: {value, nil}

  defp expired?(nil, _now), do: false
  defp expired?(expires_at, now), do: now > expires_at

  defp fetch_legacy(state, key) do
    case Catalog.fetch(state.store, key) do
      {:ok, stored} ->
        {value, expires_at} = extract_value(stored)
        {:ok, value, expires_at}

      :error ->
        {:error, :not_found}
    end
  end

  defp legacy_value(state, key) do
    case fetch_legacy(state, key) do
      {:ok, value, _expires_at} -> Compression.decompress(value)
      _ -> nil
    end
  end

  defp decompress_record(nil), do: nil
  defp decompress_record(%Record{value: value}), do: Compression.decompress(value)

  defp put_legacy(state, key, value, expires_at) do
    put_stored(state, key, %{value: value, expires_at: expires_at})
  end

  defp put_stored(state, key, stored) do
    previous_size =
      case Catalog.fetch(state.store, key) do
        {:ok, previous} -> stored_size(key, previous)
        :error -> 0
      end

    statistics = %{
      state.statistics
      | memory: state.statistics.memory + stored_size(key, stored) - previous_size
    }

    %{state | store: Catalog.put_store(state.store, key, stored), statistics: statistics}
    |> mark_statistics_key(key)
    |> track_change(:store, key)
  end

  defp delete_stored(state, key) do
    previous_size =
      case Catalog.fetch(state.store, key) do
        {:ok, previous} -> stored_size(key, previous)
        :error -> 0
      end

    statistics = %{state.statistics | memory: state.statistics.memory - previous_size}

    %{state | store: Catalog.delete_store(state.store, key), statistics: statistics}
    |> mark_statistics_key(key)
    |> track_change(:store, key)
  end

  # An ETF map has a six-byte header. Individual term sizes include their own
  # one-byte ETF version, which is absent for keys and values inside the map.
  defp stored_size(key, stored),
    do: :erlang.external_size(key) + :erlang.external_size(stored) - 2

  defp put_current_at_revision(state, key, value, expires_at, revision) do
    previous = Catalog.get(state.current, key)
    old_value = legacy_value(state, key)
    record = Record.next(value, revision, previous, expires_at)

    state
    |> save_previous_before_revision(key, previous, revision)
    |> detach_from_all_leases(key)
    |> put_record(key, record)
    |> update_indexes(key, old_value, Compression.decompress(value))
    |> Map.put(:revision, revision)
  end

  defp touch_current_at_revision(state, key, value, expires_at, revision) do
    previous = Catalog.get(state.current, key)

    record =
      case previous do
        %Record{} -> %{previous | expires_at: expires_at, mod_revision: revision}
        nil -> Record.next(value, revision, nil, expires_at)
      end

    state
    |> save_previous_before_revision(key, previous, revision)
    |> put_record(key, record)
    |> Map.put(:revision, revision)
  end

  defp delete_current_at_revision(state, key, revision) do
    case fetch_legacy(state, key) do
      {:ok, value, _expires_at} ->
        previous = Catalog.get(state.current, key)

        state
        |> save_previous_before_revision(key, previous, revision)
        |> put_history(key, revision, Record.tombstone(key, revision, previous))
        |> detach_from_all_leases(key)
        |> delete_key(key)
        |> update_indexes(key, Compression.decompress(value), nil)
        |> Map.put(:revision, revision)

      {:error, :not_found} ->
        state
    end
  end

  defp save_previous_before_revision(state, _key, nil, _revision), do: state

  defp save_previous_before_revision(state, key, %Record{} = record, revision) do
    if record.mod_revision < revision, do: save_previous(state, key, record), else: state
  end

  # The shared root must still point at the previous row when calculating
  # the legacy projection's byte delta. Only then replace both views.
  defp put_record(%{current: %Catalog{}} = state, key, %Record{} = record) do
    state
    |> put_stored(key, %{value: record.value, expires_at: record.expires_at})
    |> Catalog.put_record(key, record)
    |> track_change(:current, key)
  end

  defp put_record(state, key, %Record{} = record) do
    %{
      state
      | current: Map.put(state.current, key, record),
        current_keys: :gb_trees.enter(key, true, state.current_keys)
    }
    |> put_stored(key, %{value: record.value, expires_at: record.expires_at})
    |> track_change(:current, key)
  end

  defp delete_key(%{current: %Catalog{}} = state, key) do
    state
    |> delete_stored(key)
    |> Catalog.delete_record(key)
    |> track_change(:current, key)
  end

  defp delete_key(state, key) do
    %{
      state
      | current: Map.delete(state.current, key),
        current_keys: :gb_trees.delete_any(key, state.current_keys)
    }
    |> delete_stored(key)
    |> track_change(:current, key)
  end

  defp save_previous(state, _key, nil), do: state

  defp save_previous(state, key, %Record{} = record) do
    put_history(state, key, record.mod_revision, record)
  end

  defp put_history(state, key, revision, record) do
    revisions =
      case :gb_trees.lookup(key, state.history_keys) do
        :none -> :gb_trees.empty()
        {:value, revisions} -> revisions
      end

    history_keys =
      :gb_trees.enter(key, :gb_trees.enter(-revision, true, revisions), state.history_keys)

    %{
      state
      | history: Map.put(state.history, {key, revision}, record),
        history_keys: history_keys
    }
    |> track_change(:history, {key, revision})
  end

  defp delete_history(state, key, revision) do
    state =
      if Map.has_key?(state.history, {key, revision}),
        do: track_change(state, :history, {key, revision}),
        else: state

    history_keys =
      case :gb_trees.lookup(key, state.history_keys) do
        :none ->
          state.history_keys

        {:value, revisions} ->
          revisions = :gb_trees.delete_any(-revision, revisions)

          if :gb_trees.is_empty(revisions),
            do: :gb_trees.delete(key, state.history_keys),
            else: :gb_trees.update(key, revisions, state.history_keys)
      end

    %{state | history: Map.delete(state.history, {key, revision}), history_keys: history_keys}
  end

  defp attach_to_lease(state, _key, nil), do: state

  defp attach_to_lease(state, key, id) do
    case Map.fetch(state.leases, id) do
      {:ok, lease} ->
        keys = if key in lease.keys, do: lease.keys, else: [key | lease.keys]

        %{state | leases: Map.put(state.leases, id, %{lease | keys: keys})}
        |> track_change(:leases, id)

      :error ->
        state
    end
  end

  defp detach_from_all_leases(state, key) do
    Enum.reduce(state.leases, state, fn {id, lease}, acc ->
      keys = List.delete(lease.keys, key)
      acc = %{acc | leases: Map.put(acc.leases, id, %{lease | keys: keys})}
      if keys == lease.keys, do: acc, else: track_change(acc, :leases, id)
    end)
  end

  defp update_indexes(state, key, old_value, new_value) do
    Enum.reduce(state.indexes, state, fn {name, extractor}, acc ->
      index = Map.get(acc.index_entries, name, %{})
      old_values = Extractor.extract(extractor, old_value)
      index = remove_index_values(index, old_values, key)
      new_values = Extractor.extract(extractor, new_value)
      index = add_index_values(index, new_values, key)
      acc = %{acc | index_entries: Map.put(acc.index_entries, name, index)}

      Enum.reduce(List.wrap(old_values) ++ List.wrap(new_values), acc, fn value, acc ->
        track_change(acc, {:index, name}, value)
      end)
    end)
  end

  defp update_one_index(state, name, key, value) do
    extractor = Map.fetch!(state.indexes, name)
    index = Map.get(state.index_entries, name, %{})
    index = add_index_values(index, Extractor.extract(extractor, value), key)
    %{state | index_entries: Map.put(state.index_entries, name, index)}
  end

  defp remove_index_values(index, nil, _key), do: index

  defp remove_index_values(index, values, key) when is_list(values) do
    Enum.reduce(values, index, &remove_index_value(&2, &1, key))
  end

  defp remove_index_values(index, value, key), do: remove_index_value(index, value, key)

  defp remove_index_value(index, value, key) do
    case Map.get(index, value) do
      nil ->
        index

      keys ->
        case List.delete(keys, key) do
          [] -> Map.delete(index, value)
          remaining -> Map.put(index, value, remaining)
        end
    end
  end

  defp add_index_values(index, nil, _key), do: index

  defp add_index_values(index, values, key) when is_list(values) do
    Enum.reduce(values, index, &add_index_value(&2, &1, key))
  end

  defp add_index_values(index, value, key), do: add_index_value(index, value, key)

  defp add_index_value(index, value, key) do
    Map.update(index, value, [key], fn keys -> if key in keys, do: keys, else: [key | keys] end)
  end

  # A catalog already streams rows in key order. Sorting it would hydrate
  # every record at once during a reindex or legacy reconciliation.
  defp sorted_entries(%Catalog{} = table), do: Catalog.entries(table)
  defp sorted_entries(table), do: Enum.sort_by(table, &elem(&1, 0))

  defp rebuild_indexes(state) do
    entries = Map.new(state.indexes, fn {name, _extractor} -> {name, %{}} end)
    state = %{state | index_entries: entries}

    Enum.reduce(Catalog.entries(state.store), state, fn {key, stored}, acc ->
      {value, _expires_at} = extract_value(stored)
      update_indexes(acc, key, nil, Compression.decompress(value))
    end)
  end

  defp rebuild_indexes_deterministic(state) do
    entries = Map.new(state.indexes, fn {name, _extractor} -> {name, %{}} end)
    state = %{state | index_entries: entries}

    state =
      state.store
      |> sorted_entries()
      |> Enum.reduce(state, fn {key, stored}, acc ->
        {value, _expires_at} = extract_value(stored)
        update_indexes(acc, key, nil, Compression.decompress(value))
      end)

    index_entries =
      Map.new(state.index_entries, fn {name, bucket} ->
        {name, Map.new(bucket, fn {value, keys} -> {value, Enum.sort(keys)} end)}
      end)

    %{state | index_entries: index_entries}
  end

  defp rebuild_lease_memberships(state) do
    leases = Map.new(state.leases, fn {id, lease} -> {id, %{lease | keys: []}} end)

    leases =
      state.current
      |> sorted_entries()
      |> Enum.reduce(leases, fn
        {_key, %Record{lease_id: nil}}, acc ->
          acc

        {key, %Record{lease_id: id}}, acc ->
          Map.update!(acc, id, fn lease -> %{lease | keys: [key | lease.keys]} end)
      end)

    leases = Map.new(leases, fn {id, lease} -> {id, %{lease | keys: Enum.sort(lease.keys)}} end)
    %{state | leases: leases}
  end

  defp validate_put_many(operations) do
    if length(operations) > 500 do
      {:error, :batch_too_large}
    else
      Enum.reduce_while(operations, :ok, fn operation, :ok ->
        case validate_put(operation) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp validate_put({key, _value, expires_at}) when is_binary(key) do
    cond do
      byte_size(key) == 0 -> {:error, :invalid_key}
      not is_nil(expires_at) and not is_integer(expires_at) -> {:error, :invalid_expires_at}
      true -> :ok
    end
  end

  defp validate_put({key, _value}) when is_binary(key) do
    if byte_size(key) == 0, do: {:error, :invalid_key}, else: :ok
  end

  defp validate_put(_operation), do: {:error, :invalid_operation_format}

  defp normalize_put({key, value}), do: {key, value, nil}
  defp normalize_put({key, value, expires_at}), do: {key, value, expires_at}

  defp valid_touch?({key, ttl}) when is_binary(key) and is_integer(ttl) and ttl > 0, do: true
  defp valid_touch?(_operation), do: false

  defp batch_get(state, keys, now) do
    Enum.map(keys, fn key ->
      result =
        case fetch_legacy(state, key) do
          {:ok, value, expires_at} ->
            if expired?(expires_at, now), do: {:error, :not_found}, else: {:ok, value}

          {:error, reason} ->
            {:error, reason}
        end

      {key, result}
    end)
  end

  defp selector_match?({:key, expected}, key), do: key == expected
  defp selector_match?({:prefix, prefix}, key), do: String.starts_with?(key, prefix)
  defp selector_match?({:range, start_key, end_key}, key), do: key >= start_key and key < end_key

  # Seek using the key tree first. Rows beyond the selected interval must
  # never reach the catalog reader, even to find the end of the interval.
  defp matching_keys(%Catalog{tree: tree}, selector) do
    Stream.unfold(:gb_trees.iterator_from(selector_start(selector), tree), fn iterator ->
      case :gb_trees.next(iterator) do
        :none -> nil
        {key, _, next} -> if selector_match?(selector, key), do: {key, next}
      end
    end)
  end

  defp matching_entries(%Catalog{} = table, selector) do
    table |> matching_keys(selector) |> Stream.map(&{&1, Catalog.fetch!(table, &1)})
  end

  defp matching_entries(table, selector) do
    Stream.filter(table, fn {key, _} -> selector_match?(selector, key) end)
  end

  defp find_record_at_revision(state, key, target_revision) do
    case historical_record(state, key, target_revision) do
      nil ->
        {:error, :not_found}

      record ->
        if Record.tombstone?(record), do: {:error, :not_found}, else: {:ok, record.value}
    end
  end

  defp historical_record(state, key, revision) do
    with {:value, revisions} <- :gb_trees.lookup(key, state.history_keys),
         {negative_revision, _present, _iterator} <-
           :gb_trees.next(:gb_trees.iterator_from(-revision, revisions)) do
      Map.fetch!(state.history, {key, -negative_revision})
    else
      :none -> nil
    end
  end

  defp listing_record(state, key, nil), do: Catalog.get(state.current, key)

  defp listing_record(state, key, revision) do
    current =
      case Catalog.get(state.current, key) do
        %Record{mod_revision: modified} = record when modified <= revision -> record
        _newer_or_absent -> nil
      end

    case {current, historical_record(state, key, revision)} do
      {nil, historical} -> historical
      {current, nil} -> current
      {current, historical} when current.mod_revision >= historical.mod_revision -> current
      {_current, historical} -> historical
    end
  end

  defp list_entries(state, selector, order, revision, now, remaining) do
    current = listing_iterator(state.current_keys, selector, order)

    historical =
      if is_nil(revision),
        do: :none,
        else: listing_iterator(state.history_keys, selector, order)

    collect_list_entries(
      {order, current, historical},
      state,
      selector,
      revision,
      now,
      remaining,
      []
    )
  end

  defp listing_iterator(tree, selector, :asc),
    do: :gb_trees.next(:gb_trees.iterator_from(selector_start(selector), tree))

  defp listing_iterator(tree, selector, :desc) do
    case selector_end(selector) do
      :unbounded ->
        :gb_trees.next(:gb_trees.iterator(tree, :reversed))

      {:inclusive, key} ->
        :gb_trees.next(:gb_trees.iterator_from(key, tree, :reversed))

      {:exclusive, key} ->
        case :gb_trees.next(:gb_trees.iterator_from(key, tree, :reversed)) do
          {^key, _value, iterator} -> :gb_trees.next(iterator)
          next -> next
        end
    end
  end

  defp selector_start({:key, key}), do: key
  defp selector_start({:prefix, prefix}), do: prefix
  defp selector_start({:range, start_key, _end_key}), do: start_key

  defp selector_end({:key, key}), do: {:inclusive, key}
  defp selector_end({:range, _start_key, end_key}), do: {:exclusive, end_key}
  defp selector_end({:prefix, prefix}), do: prefix_end(prefix, byte_size(prefix))

  defp prefix_end(_prefix, 0), do: :unbounded

  defp prefix_end(prefix, size) do
    case :binary.at(prefix, size - 1) do
      255 -> prefix_end(prefix, size - 1)
      byte -> {:exclusive, binary_part(prefix, 0, size - 1) <> <<byte + 1>>}
    end
  end

  defp collect_list_entries(_iterators, _state, _selector, _revision, _now, 0, entries),
    do: Enum.reverse(entries)

  defp collect_list_entries(iterators, state, selector, revision, now, remaining, entries) do
    case next_listing_key(iterators) do
      :none ->
        Enum.reverse(entries)

      {key, next_iterators} ->
        if selector_match?(selector, key) do
          record = listing_record(state, key, revision)

          if record && not Record.tombstone?(record) && not Record.expired?(record, now) do
            collect_list_entries(next_iterators, state, selector, revision, now, remaining - 1, [
              {key, record} | entries
            ])
          else
            collect_list_entries(
              next_iterators,
              state,
              selector,
              revision,
              now,
              remaining,
              entries
            )
          end
        else
          Enum.reverse(entries)
        end
    end
  end

  defp next_listing_key({_order, :none, :none}), do: :none

  defp next_listing_key({order, {key, _value, iterator}, :none}),
    do: {key, {order, :gb_trees.next(iterator), :none}}

  defp next_listing_key({order, :none, {key, _value, iterator}}),
    do: {key, {order, :none, :gb_trees.next(iterator)}}

  defp next_listing_key(
         {order, {key, _current_value, current}, {key, _history_value, historical}}
       ),
       do: {key, {order, :gb_trees.next(current), :gb_trees.next(historical)}}

  defp next_listing_key(
         {order, {current_key, _value, iterator},
          {historical_key, _value2, _iterator} = historical}
       )
       when (order == :asc and current_key < historical_key) or
              (order == :desc and current_key > historical_key),
       do: {current_key, {order, :gb_trees.next(iterator), historical}}

  defp next_listing_key({order, current, {key, _value, iterator}}),
    do: {key, {order, current, :gb_trees.next(iterator)}}

  defp mutating_op?({:put, _, _, _}), do: true
  defp mutating_op?({:delete, _, _}), do: true
  defp mutating_op?({:touch, _, _, _}), do: true
  defp mutating_op?(_operation), do: false

  defp eval_compare({:exists, key, operation, expected}, state, now) do
    exists =
      case Catalog.get(state.current, key) do
        %Record{} = record -> not Record.expired?(record, now) and record.version > 0
        _ -> false
      end

    compare(operation, exists, expected)
  end

  defp eval_compare({:value, key, operation, expected}, state, now) do
    compare(operation, record_field(state, key, now, :value, nil), expected)
  end

  defp eval_compare({:field, key, path, operation, expected}, state, now) do
    value = record_field(state, key, now, :value, nil)
    compare(operation, extract_field(value, path), expected)
  end

  defp eval_compare({field, key, operation, expected}, state, now)
       when field in [:version, :create_revision, :mod_revision, :lease] do
    record_field =
      case field do
        :lease -> :lease_id
        other -> other
      end

    compare(operation, record_field(state, key, now, record_field, 0), expected)
  end

  defp eval_compare({:ttl, key, operation, expected}, state, now) do
    ttl =
      case Catalog.get(state.current, key) do
        %Record{} = record ->
          cond do
            Record.expired?(record, now) -> 0
            record.expires_at -> max(0, record.expires_at - now)
            true -> nil
          end

        _ ->
          0
      end

    compare(operation, ttl, expected)
  end

  defp eval_compare(_compare, _state, _now), do: false

  defp record_field(state, key, now, field, default) do
    case Catalog.get(state.current, key) do
      %Record{} = record ->
        if Record.expired?(record, now) or record.version == 0,
          do: default,
          else: Map.get(record, field, default)

      _ ->
        default
    end
  end

  defp extract_field(nil, _path), do: nil

  defp extract_field(value, path) when is_list(path) do
    get_in(value, path)
  rescue
    _error -> nil
  end

  defp compare(:==, left, right), do: left == right
  defp compare(:!=, left, right), do: left != right
  defp compare(:>, left, right) when is_number(left) and is_number(right), do: left > right
  defp compare(:>=, left, right) when is_number(left) and is_number(right), do: left >= right
  defp compare(:<, left, right) when is_number(left) and is_number(right), do: left < right
  defp compare(:<=, left, right) when is_number(left) and is_number(right), do: left <= right
  defp compare(_operation, _left, _right), do: false

  defp execute_txn_legacy({:get, selector, opts}, state, _revision, context) do
    execute_txn_get(selector, opts, state, context, :legacy)
  end

  defp execute_txn_legacy({:put, key, value, opts}, state, revision, context) do
    previous = Catalog.get(state.current, key)
    old_value = decompress_record(previous)

    expires_at =
      case Map.get(opts, :ttl) do
        nil -> nil
        ttl -> now_seconds(context) + ttl
      end

    record = Record.next(value, revision, previous, expires_at, opts)

    state =
      state
      |> save_previous(key, previous)
      |> put_record(key, record)
      |> update_indexes(key, old_value, Compression.decompress(value))
      |> attach_to_lease(key, record.lease_id)

    response =
      {:put, key, %{prev_kv: if(Map.get(opts, :prev_kv, false), do: previous, else: nil)}}

    {response, state}
  end

  defp execute_txn_legacy({:delete, selector, opts}, state, revision, _context) do
    keys = txn_delete_keys(selector, state.current)

    {previous_records, state} =
      Enum.reduce(keys, {[], state}, fn key, {records, acc} ->
        case Catalog.get(acc.current, key) do
          %Record{version: version} = previous when version > 0 ->
            old_value = Compression.decompress(previous.value)

            acc =
              acc
              |> save_previous(key, previous)
              |> put_history(key, revision, Record.tombstone(key, revision, previous))
              |> delete_key(key)
              |> update_indexes(key, old_value, nil)

            {[previous | records], acc}

          _other ->
            {records, acc}
        end
      end)

    previous_records =
      if Map.get(opts, :prev_kv, false), do: Enum.reverse(previous_records), else: []

    response = {:delete, selector, %{deleted: length(keys), prev_kvs: previous_records}}
    {response, state}
  end

  defp execute_txn_legacy({:touch, key, ttl, _opts}, state, revision, context) do
    execute_txn_touch_legacy(key, ttl, state, revision, context)
  end

  defp execute_txn_legacy(_operation, state, _revision, _context) do
    {{:error, :unsupported_op}, state}
  end

  defp execute_txn({:get, selector, opts}, state, _revision, context) do
    execute_txn_get(selector, opts, state, context, :current)
  end

  defp execute_txn({:put, key, value, opts}, state, revision, context) do
    previous = Catalog.get(state.current, key)
    old_value = decompress_record(previous)

    expires_at =
      case Map.get(opts, :ttl) do
        nil -> nil
        ttl -> now_seconds(context) + ttl
      end

    record = Record.next(value, revision, previous, expires_at, opts)

    state =
      state
      |> save_previous_before_revision(key, previous, revision)
      |> delete_history(key, revision)
      |> detach_from_all_leases(key)
      |> put_record(key, record)
      |> update_indexes(key, old_value, Compression.decompress(value))
      |> attach_to_lease(key, record.lease_id)

    response =
      {:put, key, %{prev_kv: if(Map.get(opts, :prev_kv, false), do: previous, else: nil)}}

    {response, state}
  end

  defp execute_txn({:delete, selector, opts}, state, revision, _context) do
    keys =
      selector
      |> txn_delete_keys(state.current)
      |> Enum.sort()

    {previous_records, state} =
      Enum.reduce(keys, {[], state}, fn key, {records, acc} ->
        case Catalog.get(acc.current, key) do
          %Record{version: version} = previous when version > 0 ->
            old_value = Compression.decompress(previous.value)

            acc =
              acc
              |> save_previous_before_revision(key, previous, revision)
              |> put_history(key, revision, Record.tombstone(key, revision, previous))
              |> detach_from_all_leases(key)
              |> delete_key(key)
              |> update_indexes(key, old_value, nil)

            {[previous | records], acc}

          _ ->
            {records, acc}
        end
      end)

    previous_records =
      if Map.get(opts, :prev_kv, false), do: Enum.reverse(previous_records), else: []

    response = {:delete, selector, %{deleted: length(keys), prev_kvs: previous_records}}
    {response, state}
  end

  defp execute_txn({:touch, key, ttl, _opts}, state, revision, context) do
    execute_txn_touch(key, ttl, state, revision, context)
  end

  defp execute_txn(_operation, state, _revision, _context) do
    {{:error, :unsupported_op}, state}
  end

  # Legacy nonbinary selectors retain == matching, including both 1 and 1.0.
  defp txn_delete_keys({:key, key}, current) when is_binary(key) do
    if Catalog.has_key?(current, key), do: [key], else: []
  end

  defp txn_delete_keys(selector, %Catalog{} = current),
    do: current |> matching_keys(selector) |> Enum.to_list()

  defp txn_delete_keys(selector, current) do
    current
    |> Catalog.keys()
    |> Enum.filter(&selector_match?(selector, &1))
  end

  defp execute_txn_get({:key, key} = selector, _opts, state, context, _representation) do
    now = now_seconds(context)

    records =
      case Catalog.get(state.current, key) do
        %Record{} = record ->
          if Record.expired?(record, now) or record.version == 0, do: [], else: [record]

        _other ->
          []
      end

    {{:get, selector, %{kvs: records, count: length(records)}}, state}
  end

  # Transaction ranges order by revision, then by key. Seek in key order
  # but keep only the first limit records in the requested logical order.
  defp execute_txn_get(selector, opts, %{current: %Catalog{} = table} = state, context, :current) do
    now = now_seconds(context)
    limit = Map.get(opts, :limit, 1000)

    records =
      table
      |> matching_entries(selector)
      |> Stream.reject(fn {_key, record} ->
        Record.expired?(record, now) or record.version == 0
      end)
      |> Enum.reduce(:gb_trees.empty(), fn {key, record}, acc ->
        ranked = :gb_trees.insert({record.mod_revision, key}, record, acc)

        if :gb_trees.size(ranked) > limit,
          do: elem(:gb_trees.take_largest(ranked), 2),
          else: ranked
      end)
      |> :gb_trees.values()

    {{:get, selector, %{kvs: records, count: length(records)}}, state}
  end

  defp execute_txn_get(selector, opts, state, context, representation) do
    now = now_seconds(context)
    limit = Map.get(opts, :limit, 1000)

    records =
      state.current
      |> Catalog.entries()
      |> Enum.filter(fn {key, record} ->
        selector_match?(selector, key) and not Record.expired?(record, now) and record.version > 0
      end)
      |> sort_txn_get_entries(representation)
      |> Enum.map(&elem(&1, 1))
      |> Enum.take(limit)

    {{:get, selector, %{kvs: records, count: length(records)}}, state}
  end

  defp sort_txn_get_entries(entries, :legacy) do
    Enum.sort_by(entries, fn {_key, record} -> record.mod_revision end)
  end

  defp sort_txn_get_entries(entries, :current) do
    Enum.sort_by(entries, fn {key, record} -> {record.mod_revision, key} end)
  end

  defp execute_txn_touch(key, ttl, state, revision, context) do
    now = now_seconds(context)

    case Catalog.get(state.current, key) do
      %Record{} = record ->
        if Record.expired?(record, now) or record.version == 0 do
          {{:touch, key, %{ttl: :not_found}}, state}
        else
          next_record = %{record | expires_at: now + ttl, mod_revision: revision}

          state =
            state
            |> save_previous_before_revision(key, record, revision)
            |> put_record(key, next_record)

          {{:touch, key, %{ttl: ttl}}, state}
        end

      _other ->
        {{:touch, key, %{ttl: :not_found}}, state}
    end
  end

  defp execute_txn_touch_legacy(key, ttl, state, revision, context) do
    now = now_seconds(context)

    case Catalog.get(state.current, key) do
      %Record{} = record ->
        if Record.expired?(record, now) or record.version == 0 do
          {{:touch, key, %{ttl: :not_found}}, state}
        else
          record = %{record | expires_at: now + ttl, mod_revision: revision}
          {{:touch, key, %{ttl: ttl}}, put_record(state, key, record)}
        end

      _other ->
        {{:touch, key, %{ttl: :not_found}}, state}
    end
  end

  defp txn_request_status(spec, state) do
    case Map.get(spec, :idempotency_key) do
      nil ->
        :disabled

      key when is_binary(key) and byte_size(key) > 0 ->
        request_hash = txn_request_hash(spec)

        case Map.fetch(state.requests, key) do
          {:ok, %{request_hash: ^request_hash, result: result}} -> {:hit, result}
          {:ok, _entry} -> :conflict
          :error -> {:miss, key, request_hash}
        end

      _invalid ->
        {:error, :invalid_idempotency_key}
    end
  end

  defp txn_request_hash(spec) do
    spec
    |> Map.delete(:idempotency_key)
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
  end

  defp cache_txn_request(state, key, request_hash, result, context) do
    entry = %{
      request_hash: request_hash,
      revision: result.revision,
      result: result,
      cached_at: context.op_number
    }

    minimum_revision = max(0, state.revision - @idempotency_retention_revisions)

    if Map.has_key?(state.statistics, :retention) do
      RetentionIndex.cache_request(state, key, entry, minimum_revision, @idempotency_cache_size)
    else
      cache_unindexed_request(state, key, entry, minimum_revision)
    end
  end

  defp cache_unindexed_request(state, key, entry, minimum_revision) do
    requests =
      state.requests
      |> Enum.reject(fn {_key, cached} -> cached.revision < minimum_revision end)
      |> Map.new()
      |> Map.put(key, entry)
      |> enforce_idempotency_cache_size()

    %{state | requests: requests}
  end

  defp enforce_idempotency_cache_size(requests)
       when map_size(requests) <= @idempotency_cache_size,
       do: requests

  defp enforce_idempotency_cache_size(requests) do
    overflow = map_size(requests) - @idempotency_cache_size

    oldest_keys =
      requests
      |> Enum.sort_by(fn {key, entry} -> {entry.revision, entry.cached_at, key} end)
      |> Enum.take(overflow)
      |> Enum.map(&elem(&1, 0))

    Map.drop(requests, oldest_keys)
  end
end
