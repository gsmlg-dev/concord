defmodule Turso.TemporalParamsTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  defmodule Repo do
    use Ecto.Repo, otp_app: :ex_turso, adapter: Ecto.Adapters.Turso
  end

  defmodule Event do
    use Ecto.Schema

    schema "events" do
      field(:at, :utc_datetime_usec)
      field(:local_at, :naive_datetime_usec)
    end
  end

  setup do
    previous = Application.fetch_env(:ex_turso, :datetime_type)

    on_exit(fn ->
      case previous do
        {:ok, type} -> Application.put_env(:ex_turso, :datetime_type, type)
        :error -> Application.delete_env(:ex_turso, :datetime_type)
      end
    end)

    start_supervised!({Repo, database: ":memory:", pool_size: 1, log: false})
    Repo.query!("CREATE TABLE events (id INTEGER PRIMARY KEY, at TEXT, local_at TEXT)")
    :ok
  end

  test "untyped UTC parameters match schema timestamps and preserve microseconds on upsert" do
    at = ~U[2026-12-02 20:46:10.412464Z]
    Repo.insert!(%Event{id: 1, at: at})

    assert [1] == Repo.all(from(e in Event, where: fragment("? = ?", e.at, ^at), select: e.id))

    next = DateTime.add(at, 1, :microsecond)
    upsert_timestamp(next)
    assert %Event{at: ^next} = Repo.get_by!(Event, at: next)
  end

  test "text_datetime uses the same second precision and separator in both paths" do
    Application.put_env(:ex_turso, :datetime_type, :text_datetime)
    at = ~U[2026-12-02 20:46:10.412464Z]
    local_at = DateTime.to_naive(at)
    Repo.insert!(%Event{id: 1, at: at, local_at: local_at})

    assert [[1]] ==
             Repo.query!("SELECT id FROM events WHERE at = ? AND local_at = ?", [at, local_at]).rows

    assert [[1]] ==
             Repo.query!("SELECT id FROM events WHERE at > ?", [~U[2026-12-02 01:00:00Z]]).rows

    upsert_timestamp(at)
    assert [["2026-12-02 20:46:10"]] == Repo.query!("SELECT at FROM events").rows
  end

  defp upsert_timestamp(value) do
    Repo.query!(
      """
      INSERT INTO events (id, at) VALUES (1, NULL)
      ON CONFLICT (id) DO UPDATE SET at = COALESCE(EXCLUDED.at, ?)
      """,
      [value]
    )
  end
end
