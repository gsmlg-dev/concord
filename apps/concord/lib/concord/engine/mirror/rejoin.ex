defmodule Concord.Engine.Mirror.Rejoin do
  @moduledoc false

  alias Concord.Deadline
  alias Concord.Engine.Mirror.{Lineage, Replica}

  @entries 16
  @chunks 4

  def negotiate(config, %{local: local, remote: remote} = route, deadline) do
    cond do
      local[:checkpoint_protocol] != 1 or remote[:checkpoint_protocol] != 1 ->
        :ok

      local.head != remote.head or local.pending? or remote.pending? ->
        {:error, :mirror_not_quiescent}

      Lineage.paired?(route) ->
        # The last suffix install may have advanced the receiver past its old
        # anchor. Either replica can become the sole surviving writer after arm.
        with :ok <- observe(config.local, local, deadline) do
          observe(config.peer, remote, deadline)
        end

      true ->
        activate(config, route, deadline)
    end
  end

  defp observe(node, info, deadline) do
    if info.lineage.confirmed == info.head and is_nil(info.lineage.candidate) do
      :ok
    else
      call({node, info}, {:lineage, {:observed, info.head}}, deadline)
    end
  end

  # Both anchors must be durable before the first activation. An interrupted
  # handshake may be retried at the same verified head.
  defp activate(config, route, deadline) do
    source = {config.local, route.local}
    peer = {config.peer, route.remote}
    head = route.local.head

    with :ok <- call(source, {:lineage, {:ready, head}}, deadline),
         :ok <- call(peer, {:lineage, {:ready, head}}, deadline),
         :ok <- call(peer, {:lineage, {:active, head}}, deadline),
         :ok <- call(source, {:lineage, {:active, head}}, deadline) do
      if elem(head, 0) > 0 do
        with :ok <- call(source, :checkpoint, deadline) do
          call(peer, :checkpoint, deadline)
        end
      else
        :ok
      end
    end
  end

  def track(config, route, entry, deadline) do
    if Lineage.paired?(route) do
      target = Lineage.entry_cursor(entry)
      action = {:lineage, {:sending, route.local.head, target}}

      with :ok <- call({config.local, route.local}, action, deadline) do
        call({config.peer, route.remote}, action, deadline)
      end
    else
      :ok
    end
  end

  def committed(config, route, entry, deadline) do
    if Lineage.paired?(route) do
      call(
        {config.local, route.local},
        {:lineage, {:committed, Lineage.entry_cursor(entry)}},
        deadline
      )
    else
      :ok
    end
  end

  def release({_, %{sending?: true}} = source, deadline),
    do: call(source, {:transfer, :release}, deadline)

  def release(_source, _deadline), do: :ok

  def sync({_, donor} = source, {_, receiver} = target, deadline) do
    {from, _, _} = receiver.head
    {to, _, _} = donor.head

    cond do
      from >= to ->
        release(source, deadline)

      from < Map.get(donor, :base, 0) ->
        snapshot(source, target, deadline)

      true ->
        with :ok <- release(source, deadline), do: suffix(source, target, deadline, @entries)
    end
  end

  defp suffix(_source, _target, _deadline, 0), do: :ok

  defp suffix({_, donor} = source, {node, receiver} = target, deadline, remaining) do
    {from, _, _} = receiver.head
    {to, _, _} = donor.head

    if from < to do
      with {:ok, entry} <- call(source, {:fetch, from + 1}, deadline),
           cursor = Lineage.entry_cursor(entry),
           :ok <- record(source, receiver, {:sending, receiver.head, cursor}, deadline),
           :ok <- call(target, {:install, entry}, deadline),
           :ok <- record(source, receiver, {:committed, cursor}, deadline) do
        suffix(source, {node, %{receiver | head: cursor}}, deadline, remaining - 1)
      end
    else
      :ok
    end
  end

  defp record({_, donor} = source, receiver, action, deadline) do
    if Lineage.active?(donor[:lineage]) and Lineage.active?(receiver[:lineage]) do
      call(source, {:lineage, action}, deadline)
    else
      :ok
    end
  end

  defp snapshot({_, donor} = source, {_, receiver} = target, deadline) do
    with true <-
           Lineage.active?(receiver[:lineage]) and Lineage.proves?(donor[:lineage], receiver.head),
         {:ok, offer} <- call(source, {:transfer, {:offer, receiver.head}}, deadline),
         true <- offer.source_session == donor.session and offer.identity == donor.identity,
         {:ok, offset} <- call(target, {:transfer, {:begin, offer}}, deadline) do
      result = relay(source, target, offer, offset, @chunks, deadline)

      if result != {:error, :mirror_transfer_in_progress},
        do: call(source, {:transfer, :release}, deadline)

      result
    else
      false -> {:error, :mirror_unproven_history}
      error -> error
    end
  end

  # Persist both possible committed heads before the receiving generation
  # becomes authoritative. A lost install ACK is resolved by the next :info.
  defp relay(source, target, %{bytes: offset} = offer, offset, _remaining, deadline) do
    with :ok <- call(source, {:lineage, {:sending, offer.previous, offer.cursor}}, deadline),
         :ok <- call(target, {:transfer, {:install, offer}}, deadline) do
      call(source, {:lineage, {:committed, offer.cursor}}, deadline)
    end
  end

  defp relay(_source, _target, _offer, _offset, 0, _deadline),
    do: {:error, :mirror_transfer_in_progress}

  defp relay(source, target, offer, offset, remaining, deadline) do
    with {:ok, data} <- call(source, {:transfer, {:read, offer, offset}}, deadline),
         {:ok, next} <- call(target, {:transfer, {:chunk, offer, offset, data}}, deadline) do
      relay(source, target, offer, next, remaining - 1, deadline)
    end
  end

  defp call({node, info}, action, deadline) do
    with :ok <- Deadline.check(deadline) do
      Replica.call(node, {info.session, action}, Deadline.remaining(deadline))
    end
  end
end
