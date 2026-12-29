defmodule Concord.StateMachine.CatalogTest do
  use ExUnit.Case, async: true

  alias Concord.StateMachine.Core
  alias Concord.StateMachine.Core.{Catalog, Context, RetentionIndex}

  defp context(n), do: Context.new!(op_number: n, timestamp_ms: n * 1000)

  defp pair do
    initial = RetentionIndex.attach(Core.init())
    {initial, Catalog.install(initial, :gb_trees.empty(), nil, %{})}
  end

  defp compare_step({original, ordered}, command, n) do
    version = if match?({:compare_and_swap, _, _, _, _}, command), do: 2, else: 1
    {reply, plain, changes} = Core.apply_with_changes(version, context(n), command, original)
    refute match?({:error, _}, reply)

    assert {^reply, projected, ^changes} =
             Core.apply_with_changes(version, context(n), command, ordered)

    assert_projection(plain, projected)
    {plain, projected}
  end

  defp assert_projection(plain, projected) do
    assert %Catalog{tree: root} = projected.current
    assert %Catalog{tree: ^root} = projected.store
    assert projected.current_keys === root
    assert plain.store === Map.new(Catalog.entries(projected.store))
    assert plain.current === Map.new(Catalog.entries(projected.current))
    assert plain.statistics.memory === :erlang.external_size(plain.store)

    assert Map.delete(plain.statistics, :checked_projection) ===
             Map.delete(projected.statistics, :checked_projection)

    omitted = [:store, :current, :current_keys, :statistics]
    assert Map.drop(plain, omitted) === Map.drop(projected, omitted)
  end

  test "writes, CAS, leases, indexes, idempotency and retention match the map state" do
    txn =
      {:txn,
       %{
         idempotency_key: "request",
         compare: [{:exists, "a", :==, true}],
         success: [
           {:put, "a", %{tag: 3}, %{prev_kv: true}},
           {:put, "ab", %{tag: 4}, %{lease: 1}},
           {:get, {:prefix, "a"}, %{limit: 2}}
         ]
       }}

    commands = [
      {:create_index, "tags", {:map_get, :tag}},
      {:grant_lease, 60, %{}},
      {:put, "a", %{tag: 1}, %{lease: 1}},
      {:compare_and_swap, "a", %{tag: 2}, 2, %{}},
      {:compare_and_swap, "a", :stale, 2, %{}},
      txn,
      txn,
      {:put_many, [{"b", %{tag: 5}}, {"c", %{tag: 6}, 9}]},
      {:reindex, "tags"},
      :cleanup_expired,
      {:touch_many, [{"a", 60}, {"b", 90}]},
      {:revoke_lease, 1, %{}},
      {:delete_many, ["b", "missing"]},
      {:delete, "a", %{prev_kv: true}}
    ]

    {plain, projected} =
      commands
      |> Enum.with_index(1)
      |> Enum.reduce(pair(), fn {cmd, n}, pair -> compare_step(pair, cmd, n) end)

    floor = plain.revision - 1
    {plain, changes} = Core.compact_history(plain, floor, 256)
    assert {projected, ^changes} = Core.compact_history(projected, floor, 256)
    assert_projection(plain, projected)
  end

  test "binary ranges preserve revision ordering, ties, expiry and historical lists" do
    rows = for i <- 0..127, do: {<<255, i>>, i}
    initial = compare_step(pair(), {:put_many, [{"a", :outside} | rows]}, 1)
    next = compare_step(initial, {:put, <<255, 0>>, :newer}, 2)
    {plain, ordered} = compare_step(next, {:put, <<255, 1>>, :expired, 3}, 3)

    for selector <- [{:prefix, <<255>>}, {:range, <<255, 2>>, <<255, 124>>}],
        limit <- [1, 7, 1000] do
      cmd = {:txn, %{success: [{:get, selector, %{limit: limit}}]}}
      compare_step({plain, ordered}, cmd, 4)

      for order <- [:asc, :desc], revision <- [1, nil] do
        query = {:list, selector, %{order: order, revision: revision, limit: limit}}
        assert Core.query(query, plain, context(4)) === Core.query(query, ordered, context(4))
      end
    end

    compare_step(
      {plain, ordered},
      {:txn, %{success: [{:delete, {:range, <<255, 1>>, <<255, 9>>}, %{prev_kv: true}}]}},
      5
    )
  end

  test "prefix and range reads never resolve rows outside the selected interval" do
    {plain, _} = compare_step(pair(), {:put_many, [{"a", 1}, {"b", 2}, {"c", 3}]}, 1)
    tree = :gb_trees.from_orddict([{"a", :ref}, {"b", :ref}, {"c", :ref}])
    reader = fn "b", :ref -> plain.current["b"] end
    ordered = Catalog.install(plain, tree, reader, %{})
    assert {:ok, [{"b", 2}]} = Core.query({:prefix_scan, "b"}, ordered, context(2))

    statistics =
      Map.put(ordered.statistics, :checked_projection, {ordered.store, ordered.current})

    checked = %{ordered | statistics: statistics}
    command = {:txn, %{success: [{:get, {:range, "b", "c"}, %{limit: 1}}]}}
    {expected, _} = Core.apply(context(2), command, plain)
    assert {^expected, _} = Core.apply(context(2), command, checked)
  end

  test "legacy backup forms retain exact bytes until replacement and deletion" do
    initial = RetentionIndex.attach(Core.init())

    {:ok, plain} =
      Core.apply(context(1), {:restore_backup, [{"a", :raw}, {"b", {"ttl", 100}}]}, initial)

    tree = :gb_trees.from_orddict(Enum.sort(plain.current))
    ordered = Catalog.install(plain, tree, nil, plain.store)
    assert_projection(plain, ordered)
    pair = compare_step({plain, ordered}, {:touch, "b", 30}, 2)
    {_, projected} = compare_step(pair, {:delete, "a"}, 3)
    assert projected.store.overrides == %{}
  end

  test "the internal restore path validates rows, override values and lease links" do
    pair = compare_step(pair(), {:grant_lease, 60, %{}}, 1)
    {plain, ordered} = compare_step(pair, {:put, "a", 1, %{lease: 1}}, 2)
    assert {:ok, snapshot} = Core.snapshot(ordered)
    assert {:ok, restored} = Core.restore_catalog(snapshot)
    assert_projection(plain, RetentionIndex.attach(restored))

    bad_value = put_in(snapshot.state.store.overrides, %{"a" => 1.0})
    missing_link = put_in(snapshot.state.leases[1].keys, [])
    future = put_in(snapshot.state.revision, 1)

    for invalid <- [bad_value, missing_link, future] do
      assert {:error, _} = Core.restore_catalog(invalid)
    end
  end

  test "ordinary snapshot and legacy restore reject local catalog handles" do
    {_, ordered} = pair()
    assert {:error, _} = Core.restore(ordered)
    assert {:error, _} = Core.restore(%{__concord_snapshot_version__: 4, state: ordered})
    assert {:error, _} = Core.restore(Map.from_struct(ordered))
    assert {:error, _} = Core.restore({:concord_kv, %{__kv_data__: ordered.store}})
    assert {:error, _} = Core.restore({:concord_kv, %{__current_data__: ordered.current}})
    assert {:error, _} = Core.restore([{:__struct__, Catalog}])
  end
end
