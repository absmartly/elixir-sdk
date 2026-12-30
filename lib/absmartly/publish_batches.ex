defmodule ABSmartly.PublishBatches do
  @moduledoc false

  @target_bytes 9 * 1024 * 1024
  @max_bytes 10 * 1024 * 1024
  @max_messages 9_000
  @recovery_attempts 32
  @too_large {:error, "Client error: 413"}

  def run(events, deferred, publish, progress) do
    limit = max(1, div(@max_messages, max(1, length(events["units"]))))

    envelope =
      events
      |> Map.merge(%{"exposures" => [], "goals" => []})
      |> Map.update!("attributes", &fragment/1)
      |> Map.update!("units", &fragment/1)

    bytes = IO.iodata_length(Jason.encode_to_iodata!(envelope))

    if bytes >= @max_bytes do
      {:error, "Publish metadata exceeds the collector size limit"}
    else
      items =
        for key <- ["exposures", "goals"],
            {event, i} <- Enum.with_index(events[key]),
            do: {{key, i}, event}

      {retry, fresh} = Enum.split_with(items, fn {id, _} -> Map.has_key?(deferred, id) end)

      config = %{
        envelope: envelope,
        bytes: bytes,
        limit: limit,
        publish: publish,
        progress: progress,
        retry: Enum.sort_by(retry, fn {id, _} -> Map.fetch!(deferred, id) end),
        remaining: nil
      }

      next(fresh, config, limit, :none, :ok)
    end
  rescue
    error in Jason.EncodeError -> {:error, "Failed to encode events: #{Exception.message(error)}"}
  end

  defp next([], %{retry: []}, _, _, result), do: result
  defp next(_, %{remaining: 0}, _, _, _), do: @too_large

  defp next([], config, limit, rejected, result) do
    next(config.retry, %{config | retry: []}, limit, rejected, result)
  end

  defp next(items, config, limit, rejected, result) do
    {batch, rest, count, bytes} = take(items, config.envelope, config.bytes, limit, 0)

    if bytes > @max_bytes do
      config.progress.({:defer, elem(hd(items), 0)})
      rejected = if rejected == :retry, do: :single, else: rejected
      next(rest, config, limit, rejected, {:error, "Event exceeds the collector size limit"})
    else
      body =
        batch
        |> Map.update!("exposures", &Enum.reverse/1)
        |> Map.update!("goals", &Enum.reverse/1)
        |> Jason.encode!()

      response = config.publish.(body, config.remaining != nil)
      config = consume_attempt(config, response)

      case response do
        :ok ->
          ids = items |> Enum.take(count) |> Enum.map(&elem(&1, 0))
          config.progress.({:accepted, ids})
          next(rest, config, if(rejected == :none, do: limit, else: config.limit), :none, result)

        :too_large when count > 1 ->
          next(items, config, div(count + 1, 2), rejected, result)

        :too_large ->
          config.progress.({:defer, elem(hd(items), 0)})

          case {rejected, config.retry} do
            {:single, _} ->
              @too_large

            {:none, [item | retry]} when rest != [] ->
              next([item | rest], %{config | retry: retry}, 1, :retry, @too_large)

            _ ->
              next(rest, config, limit, :single, @too_large)
          end

        {:error, _} = error ->
          error
      end
    end
  end

  defp consume_attempt(%{remaining: nil} = config, :too_large),
    do: %{config | remaining: @recovery_attempts}

  defp consume_attempt(%{remaining: nil} = config, _), do: config
  defp consume_attempt(config, _), do: %{config | remaining: config.remaining - 1}

  defp take(items, batch, bytes, limit, count) when count == limit or items == [],
    do: {batch, items, count, bytes}

  defp take([{{key, _}, event} | rest] = items, batch, bytes, limit, count) do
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
end
