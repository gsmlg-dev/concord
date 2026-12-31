defmodule Concord.Engine.Mirror do
  @moduledoc """
  Opt-in two-host storage engine with a single active writer.

  Both peers must agree on a stable group identifier, the initial primary,
  and the two distributed Erlang node identities. Use a dedicated journal
  path. A newly started replica cannot write alone until it has established
  an eligible copy with its peer. Committed writes replicate synchronously
  when both replicas are eligible. A surviving eligible replica continues
  alone and transfers the missing log suffix when its peer returns.

  The deployment must guarantee exclusive write admission when peers cannot
  communicate, including for background producers. Concord requires explicit
  acknowledgment of that guarantee through the `:assume_single_writer` flag.
  The pair does not implement partition-tolerant quorum or fencing.

  Set `materialized_views: :compact` to omit the legacy store and current
  ETS mirrors on this replica. The default `:full` preserves both tables.
  Public reads use Core in either mode. Change this setting on restart.

  Set `catalog_backend: :ordered` for a single ordered in-memory tree or
  `:disk` for a local, disposable row file with an in-memory ordered index.
  Both select compact views and require checkpointing. With `:disk`, the
  parent of the journal directory must be writable and support unlinking
  open files. The default `:maps` keeps the original state representation.

  Applications with external artifacts may configure a replication hook
  module implementing the callbacks below. Rejoin publishes metadata replay
  before checking the current artifacts. While recovery runs, any locally
  committed tracked publications missing from the peer require another check.
  The two commit hooks run in the replica process and must not call Concord.
  """

  use Supervisor

  @behaviour Concord.Engine

  alias Concord.{CommandSchema, Deadline, QuerySchema, Validation}
  alias Concord.Engine.Mirror.{Coordinator, Replica}

  @callback tracks_key?(binary()) :: boolean()
  @callback before_commit([{binary(), term()}], node()) :: :ok | {:error, term()}
  @callback before_replicate([{binary(), term()}], node()) :: :ok | {:error, term()}
  @callback recover_peer(node()) :: :ok | {:error, term()}

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    config = config!(opts)

    Supervisor.init(
      [
        {Replica, config},
        {Task.Supervisor, name: __MODULE__.RecoverySupervisor},
        {Coordinator, config}
      ],
      strategy: :one_for_all
    )
  end

  @impl Concord.Engine
  def command(command, opts \\ []) do
    with :ok <- Validation.validate_command_size(command),
         :ok <- CommandSchema.validate_emission(command) do
      command = CommandSchema.normalize_emission(command)
      mode = Process.get({__MODULE__, :write_mode}, :available)
      request({:command, command, mode}, opts)
    end
  end

  @doc """
  Requires synchronous commit on both peers for commands in this process.

  Use this scope for autonomously scheduled writes that must pause when a peer
  is unavailable. It is restored when the function returns or raises, and does
  not propagate to child processes.
  """
  def with_paired_writes(fun) when is_function(fun, 0) do
    key = {__MODULE__, :write_mode}
    previous = Process.put(key, :paired)

    try do
      fun.()
    after
      if previous == nil, do: Process.delete(key), else: Process.put(key, previous)
    end
  end

  @impl Concord.Engine
  def query(query, opts \\ []) do
    with :ok <- validate_query(query),
         :ok <- QuerySchema.validate(query) do
      request({:query, query}, opts)
    end
  end

  @impl Concord.Engine
  def status(opts \\ []), do: request(:status, opts)

  @doc """
  Gets the local admission and routing state without computing storage stats.
  """
  def routing_status(opts \\ []), do: request(:routing_status, opts)

  @impl Concord.Engine
  def members(opts \\ []) do
    with {:ok, status} <- status(opts) do
      {:ok, Enum.map(status.cluster.members, &{&1, &1})}
    end
  end

  @doc """
  Gets the current routing leader, or an error while the replica starts up.
  """
  @spec leader(keyword()) :: {:ok, node()} | {:error, term()}
  def leader(opts \\ []) do
    case routing_status(opts) do
      {:ok, %{leader: nil}} -> {:error, :cluster_not_ready}
      {:ok, %{leader: leader}} -> {:ok, leader}
      error -> error
    end
  end

  @doc """
  Requests a physical checkpoint of the local replica at its current committed head.

  Returns once scheduled. Inspect the local generation and base via checkpoint_status/0.
  No peer is promoted and no MVCC history is retired by this call.
  """
  def checkpoint, do: Replica.call(node(), :checkpoint)

  @doc "Returns the local storage counters without routing to the peer."
  def checkpoint_status, do: Replica.call(node(), :checkpoint_status)

  @doc false
  def cleanup_periodically(opts), do: request(:cleanup_expired_if_mirrored, opts)

  defp request(message, opts) do
    deadline = Deadline.start(opts)

    case call(node(), message, deadline) do
      {:redirect, leader} ->
        case call(leader, message, deadline) do
          {:redirect, _changed_leader} -> {:error, :cluster_not_ready}
          reply -> reply
        end

      reply ->
        reply
    end
  end

  defp call(target, message, deadline) do
    with :ok <- Deadline.check(deadline) do
      Coordinator.call(target, message, Deadline.remaining(deadline))
    end
  end

  defp validate_query(query) do
    case Validation.validate_term(query) do
      :ok -> :ok
      {:error, reason} -> {:error, {:invalid_query, reason}}
    end
  end

  defp config!(opts) do
    local = node()
    peer = Keyword.fetch!(opts, :peer)
    primary = Keyword.fetch!(opts, :primary)
    group = Keyword.fetch!(opts, :group)
    path = Keyword.fetch!(opts, :path)
    bootstrap = Keyword.get(opts, :bootstrap, false)
    command_version = Keyword.get(opts, :command_version, 1)
    replication_hook = Keyword.get(opts, :replication_hook)

    unless Keyword.get(opts, :assume_single_writer) == true and
             Node.alive?() and Node.get_cookie() not in [:nocookie, :cookie] and
             is_atom(peer) and peer not in [nil, local, :nonode@nohost] and
             primary in [local, peer] and not is_nil(group) and
             is_binary(path) and path != "" and is_boolean(bootstrap) and
             command_version in [1, 2] and
             valid_hook?(replication_hook) do
      raise ArgumentError, "invalid two-host mirror configuration"
    end

    {backend, views} = catalog_options!(opts)
    options = checkpoint_options!(opts, backend)

    Map.merge(options, %{
      local: local,
      members: [primary, if(primary == local, do: peer, else: local)],
      peer: peer,
      primary: primary,
      group: group,
      path: path,
      bootstrap: bootstrap,
      command_version: command_version,
      catalog_backend: backend,
      materialized_views: views,
      replication_hook: replication_hook
    })
  end

  defp catalog_options!(opts) do
    backend = Keyword.get(opts, :catalog_backend, :maps)

    views =
      Keyword.get(opts, :materialized_views, if(backend == :maps, do: :full, else: :compact))

    unless backend == :maps or
             (backend in [:ordered, :disk] and views == :compact and
                Keyword.get(opts, :checkpoint) == true) do
      raise ArgumentError,
            "invalid Mirror catalog_backend or incompatible checkpoint/views options"
    end

    unless views in [:full, :compact] do
      raise ArgumentError, "invalid Mirror materialized_views option"
    end

    {backend, views}
  end

  defp checkpoint_options!(opts, backend) do
    defaults = %{
      checkpoint: false,
      checkpoint_ops: 4096,
      checkpoint_bytes: 16 * 1_048_576,
      checkpoint_interval_ms: if(backend == :disk, do: 900_000, else: 60_000),
      checkpoint_max_bytes: 512 * 1_048_576,
      wal_hard_bytes: 32 * 1_048_576,
      journal_max_bytes: 32 * 1_048_576,
      retain_revisions: 1024,
      retention_batch_size: 256,
      history_max_bytes: 32 * 1_048_576,
      requests_max_bytes: :infinity
    }

    options = Map.new(defaults, fn {key, default} -> {key, Keyword.get(opts, key, default)} end)

    valid =
      Enum.all?(options, fn
        {:checkpoint, value} -> is_boolean(value)
        {:retention_batch_size, value} -> value in 1..4096
        {:requests_max_bytes, :infinity} -> true
        {_key, value} -> is_integer(value) and value > 0
      end)

    unless valid and options.checkpoint_bytes + 8192 < options.wal_hard_bytes do
      raise ArgumentError, "invalid Mirror checkpoint or retention limits"
    end

    options
  end

  defp valid_hook?(nil), do: true

  defp valid_hook?(module) when is_atom(module) do
    Code.ensure_loaded?(module) and
      Enum.all?(__MODULE__.behaviour_info(:callbacks), fn {function, arity} ->
        function_exported?(module, function, arity)
      end)
  end

  defp valid_hook?(_module), do: false
end
