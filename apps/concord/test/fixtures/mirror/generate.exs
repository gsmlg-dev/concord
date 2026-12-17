# Run from the *original release's* apps/concord with mix run --no-start
# and pass the tag and destination directory. No production inputs.
alias Concord.Engine.Mirror.Journal

[tag, out] = System.argv()
true = tag in ["3.2.1", "3.2.2"]

for version <- [1, 2] do
  path = Path.join(System.tmp_dir!(), Base.url_encode64(:crypto.strong_rand_bytes(18)))

  config = %{
    path: path,
    group: "fixture",
    local: :one,
    primary: :one,
    members: [:one, :two],
    command_version: version,
    bootstrap: true
  }

  {:ok, journal} = Journal.open(config)

  commands = [
    {:put, "k", 1},
    {:put, "k", 2},
    {:txn,
     %{
       idempotency_key: "receipt",
       compare: [{:value, "k", :==, 2}],
       success: [{:put, "guard", "value", %{}}],
       failure: []
     }},
    {:put, "expires", "ttl", %{ttl: 300}}
  ]

  journal =
    Enum.reduce(commands, journal, fn command, journal ->
      entry = Journal.entry(journal, :one, 1_700_000_000_000 + journal.committed, command)
      {:ok, prepared} = Journal.prepare(journal, entry)
      {:ok, committed} = Journal.commit(prepared, entry)
      committed
    end)

  entry = Journal.entry(journal, :one, 1_700_000_000_005, {:put, "pending", 42}, :paired)
  {:ok, _} = Journal.prepare(journal, entry)
  wal = File.read!(Path.join(path, "replica.wal"))
  File.write!(Path.join(out, "#{tag}-v#{version}.wal.b64"), Base.encode64(wal) <> "\n")
  File.rm_rf!(path)
end
