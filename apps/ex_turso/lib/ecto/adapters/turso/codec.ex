if Code.ensure_loaded?(Ecto.Type) do
  defmodule Ecto.Adapters.Turso.Codec do
    @moduledoc false

    def bool_decode(0), do: {:ok, false}
    def bool_decode("0"), do: {:ok, false}
    def bool_decode("FALSE"), do: {:ok, false}
    def bool_decode(1), do: {:ok, true}
    def bool_decode("1"), do: {:ok, true}
    def bool_decode("TRUE"), do: {:ok, true}
    def bool_decode(v), do: {:ok, v}

    def json_decode(v) when is_binary(v) do
      case Application.get_env(:ex_turso, :json_library, Jason).decode(v) do
        {:ok, decoded} -> {:ok, decoded}
        {:error, _reason} -> :error
      end
    end

    def json_decode(v), do: {:ok, v}

    def float_decode(%Decimal{} = decimal), do: {:ok, Decimal.to_float(decimal)}
    def float_decode(x) when is_integer(x), do: {:ok, x / 1}
    def float_decode(x), do: {:ok, x}

    def decimal_decode(nil), do: {:ok, nil}

    def decimal_decode(x) when is_float(x) do
      {:ok, Decimal.from_float(x)}
    catch
      Decimal.Error -> :error
    end

    def decimal_decode(x) when is_binary(x) or is_integer(x) do
      {:ok, Decimal.new(x)}
    catch
      Decimal.Error -> :error
    end

    def decimal_decode(_), do: :error

    def utc_datetime_decode(nil), do: {:ok, nil}

    def utc_datetime_decode(val) do
      with {:ok, naive} <- NaiveDateTime.from_iso8601(val),
           {:ok, dt} <- DateTime.from_naive(naive, "Etc/UTC") do
        {:ok, dt}
      else
        _ -> :error
      end
    end

    def naive_datetime_decode(nil), do: {:ok, nil}

    def naive_datetime_decode(val) do
      case NaiveDateTime.from_iso8601(val) do
        {:ok, dt} -> {:ok, dt}
        _ -> :error
      end
    end

    def date_decode(nil), do: {:ok, nil}

    def date_decode(val) do
      case Date.from_iso8601(val) do
        {:ok, d} -> {:ok, d}
        _ -> :error
      end
    end

    def date_encode(val), do: date_encode(val, :iso8601)

    def date_encode(%Date{} = val, :iso8601) do
      case Date.to_iso8601(val) do
        date when is_bitstring(date) -> {:ok, date}
        _ -> :error
      end
    end

    def time_decode(nil), do: {:ok, nil}

    def time_decode(%Time{} = value) do
      {:ok, value}
    end

    def time_decode(value) do
      case Time.from_iso8601(value) do
        {:ok, _time} = result -> result
        {:error, _} -> :error
      end
    end

    def json_encode(value) when is_bitstring(value), do: {:ok, value}

    def json_encode(value) do
      {:ok, Application.get_env(:ex_turso, :json_library, Jason).encode!(value)}
    rescue
      _err -> :error
    end

    def blob_encode(nil), do: {:ok, nil}
    def blob_encode(value), do: {:ok, {:blob, value}}

    def bool_encode(nil), do: {:ok, nil}
    def bool_encode(false), do: {:ok, 0}
    def bool_encode(true), do: {:ok, 1}

    def decimal_encode(nil), do: {:ok, nil}

    def decimal_encode(%Decimal{} = x) do
      {:ok, Decimal.to_string(x, :normal)}
    end

    def time_encode(nil), do: {:ok, nil}
    def time_encode(%Time{} = value), do: {:ok, Time.to_iso8601(value)}

    def utc_datetime_encode(nil, type) when type in [:iso8601, :text_datetime], do: {:ok, nil}

    def utc_datetime_encode(%DateTime{time_zone: "Etc/UTC"} = value, type) do
      {:ok, Turso.Temporal.datetime(value, type)}
    end

    def naive_datetime_encode(nil, type) when type in [:iso8601, :text_datetime], do: {:ok, nil}

    def naive_datetime_encode(value, type) do
      {:ok, Turso.Temporal.datetime(value, type)}
    end
  end
end
