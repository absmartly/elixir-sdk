defmodule ABSmartly.HTTP.ContentDecoding do
  @moduledoc false

  # A context body is decoded to at most this many bytes, so a small
  # compressed body cannot expand without bound in memory (hackney's default
  # maximum body size).
  @max_decoded_size 512 * 1024 * 1024

  @compile {:no_warn_undefined, [:brotli_nif]}

  # The :max_decoded_size setting lets tests use a small limit.
  def max_decoded_size, do: Application.get_env(:absmartly, :max_decoded_size, @max_decoded_size)

  def accept_encoding, do: if(brotli_available?(), do: "br, gzip", else: "gzip")

  # Loaded once, under a lock so concurrent first fetches do not each retry
  # it: a NIF that fails to load logs a warning on every attempt. The
  # :brotli_nif setting lets tests stand in another module.
  defp brotli_available? do
    module = Application.get_env(:absmartly, :brotli_nif, :brotli_nif)
    key = {__MODULE__, module}

    case :persistent_term.get(key, nil) do
      nil ->
        :global.trans(
          {key, self()},
          fn ->
            case :persistent_term.get(key, nil) do
              nil ->
                available? = Code.ensure_loaded?(module)
                :persistent_term.put(key, available?)
                available?

              available? ->
                available?
            end
          end,
          [node()]
        )

      available? ->
        available?
    end
  end

  def decode(%HTTPoison.Response{headers: headers, body: body}) do
    codings =
      for {name, value} <- headers,
          String.downcase(name) == "content-encoding",
          coding <- String.split(value, ","),
          coding = coding |> String.trim() |> String.downcase(),
          coding not in ["", "identity"],
          do: coding

    # Listed in the order applied, so undone last first.
    Enum.reduce_while(Enum.reverse(codings), {:ok, body}, fn coding, {:ok, data} ->
      case decode_coding(coding, data) do
        {:ok, decoded} -> {:cont, {:ok, decoded}}
        :error -> {:halt, {:error, "Invalid JSON response"}}
      end
    end)
  end

  defp decode_coding(coding, data) when coding in ["gzip", "x-gzip"],
    do: gunzip(data, max_decoded_size())

  defp decode_coding("br", data),
    do: if(brotli_available?(), do: unbrotli(data, max_decoded_size()), else: {:ok, data})

  defp decode_coding(_coding, data), do: {:ok, data}

  # Every gzip member is decoded, as `:zlib.gunzip/1` does; bytes after the
  # last member, or a missing trailer, fail.
  def gunzip(data, max) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 31, :reset)
      inflate(z, :zlib.safeInflate(z, data), [], 0, max)
    rescue
      ErlangError -> :error
    after
      :zlib.close(z)
    end
  end

  defp inflate(z, {status, chunk}, acc, size, max) do
    size = size + IO.iodata_length(chunk)

    cond do
      size > max -> :error
      status == :continue -> inflate(z, :zlib.safeInflate(z, []), [acc | chunk], size, max)
      :zlib.inflateEnd(z) == :ok -> {:ok, IO.iodata_to_binary([acc | chunk])}
    end
  end

  # Drives the decoder NIF directly: it decodes into its own window-sized
  # buffer and stops when that is full, so each output chunk is checked
  # against `max` as it is taken. The NIF does not report input left unread
  # once the stream ends, so the last byte is fed on its own: a stream that
  # ends before it leaves bytes unread.
  def unbrotli(data, max) when byte_size(data) > 0 do
    decoder = :brotli_nif.decoder_create()
    {head, last} = :erlang.split_binary(data, byte_size(data) - 1)

    with {:more_input, acc, size} <- stream(decoder, head, [], 0, max),
         {:ok, acc, _size} <- stream(decoder, last, acc, size, max) do
      {:ok, IO.iodata_to_binary(acc)}
    else
      _ -> :error
    end
  rescue
    ErlangError -> :error
  end

  def unbrotli(_data, _max), do: :error

  defp stream(decoder, data, acc, size, max) do
    status = :brotli_nif.decoder_decompress_stream(decoder, data)

    with {:ok, acc, size} <- take_output(decoder, acc, size, max) do
      case status do
        :ok ->
          {:ok, acc, size}

        {:more_input, 0} ->
          {:more_input, acc, size}

        {:more_output, left} ->
          stream(decoder, binary_part(data, byte_size(data) - left, left), acc, size, max)

        _error ->
          :error
      end
    end
  end

  defp take_output(decoder, acc, size, max) do
    case :brotli_nif.decoder_take_output(decoder) do
      <<>> ->
        {:ok, acc, size}

      chunk ->
        size = size + byte_size(chunk)
        if size > max, do: :error, else: take_output(decoder, [acc | chunk], size, max)
    end
  end
end
