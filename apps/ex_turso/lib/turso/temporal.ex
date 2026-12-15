defmodule Turso.Temporal do
  @moduledoc false

  # Text comparisons require identical representations for typed and untyped values.
  def datetime_type, do: Application.get_env(:ex_turso, :datetime_type, :iso8601)

  def datetime(value, type \\ datetime_type())

  def datetime(%DateTime{time_zone: "Etc/UTC"} = value, :iso8601), do: DateTime.to_iso8601(value)
  def datetime(%NaiveDateTime{} = value, :iso8601), do: NaiveDateTime.to_iso8601(value)
  def datetime(value, :text_datetime), do: Calendar.strftime(value, "%Y-%m-%d %H:%M:%S")

  def datetime(_value, type) do
    raise ArgumentError,
          "expected datetime type to be either `:iso8601` or `:text_datetime`, but received #{inspect(type)}"
  end
end
