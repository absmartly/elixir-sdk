defmodule ABSmartly.PublishBatches do
  @moduledoc false

  @target_bytes 9 * 1024 * 1024
  @max_bytes 10 * 1024 * 1024
  @max_messages 9_000
  @too_large {:error, "Client error: 413"}

  def run(events, publish, accepted) do
    limit = max(1, div(@max_messages, max(1, length(events["units"]))))

    envelope =
      events
      |> Map.merge(%{"exposures" => [], "goals" => []})
      |> Map.update!("attributes", &fragment/1)
      |> Map.update!("units", &fragment/1)

    bytes = encoded_size(envelope)

    if bytes >= @max_bytes do
      {:error, "Publish metadata exceeds the collector size limit"}
    else
      items =
        Enum.map(events["exposures"], &{"exposures", &1}) ++
          Enum.map(events["goals"], &{"goals", &1})

      config = %{
        envelope: envelope,
        bytes: bytes,
        limit: limit,
        publish: publish,
        accepted: accepted
      }

      next(items, config, limit, 0, 0, :ok)
    end
  rescue
    error in Jason.EncodeError -> {:error, "Failed to encode events: #{Exception.message(error)}"}
  end

  defp next([], _, _, _, _, result), do: result

  defp next(items, config, limit, index, rejected, result) do
    {batch, rest, count, bytes} = take(items, config.envelope, config.bytes, limit, 0)

    response =
      if bytes > @max_bytes do
        :oversized
      else
        body =
          batch
          |> Map.update!("exposures", &Enum.reverse/1)
          |> Map.update!("goals", &Enum.reverse/1)

        config.publish.(Jason.encode!(body))
      end

    case response do
      :ok ->
        config.accepted.(index..(index + count - 1))

        next(
          rest,
          config,
          if(rejected > 0, do: config.limit, else: limit),
          index + count,
          0,
          result
        )

      :too_large when count > 1 ->
        next(items, config, div(count + 1, 2), index, rejected, result)

      :too_large when rejected == 0 ->
        next(rest, config, limit, index + 1, 1, @too_large)

      :too_large ->
        @too_large

      :oversized ->
        next(
          rest,
          config,
          limit,
          index + 1,
          rejected,
          {:error, "Event exceeds the collector size limit"}
        )

      {:error, _} = error ->
        error
    end
  end

  defp take(items, batch, bytes, limit, count) when count == limit or items == [],
    do: {batch, items, count, bytes}

  defp take([{key, event} | rest] = items, batch, bytes, limit, count) do
    encoded = Jason.encode_to_iodata!(event)
    size = bytes + IO.iodata_length(encoded) + if(batch[key] == [], do: 0, else: 1)

    if count > 0 and size > @target_bytes do
      {batch, items, count, bytes}
    else
      batch = Map.put(batch, key, [Jason.Fragment.new(encoded) | batch[key]])
      take(rest, batch, size, limit, count + 1)
    end
  end

  defp fragment(value), do: Jason.Fragment.new(Jason.encode_to_iodata!(value))
  defp encoded_size(value), do: IO.iodata_length(Jason.encode_to_iodata!(value))
end
