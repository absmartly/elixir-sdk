defmodule ABSmartly.HTTP.Client do
  @moduledoc """
  HTTP client for ABSmartly API with retry logic.

  """

  require Logger

  @default_timeout 30_000

  # A context body is decoded to at most this many bytes, so a small
  # compressed body cannot expand without bound in memory (hackney's default
  # maximum body size).
  @max_decoded_size 512 * 1024 * 1024

  # brotli is an optional dependency: br is requested and decoded only when the
  # application includes it.
  @compile {:no_warn_undefined, [:brotli_decoder]}

  # "<name>/<version>", e.g. "absmartly-elixir-sdk/1.1.0", so the collector can
  # report which SDK and version sent each request. The version is the one in
  # mix.exs, which is also the version published to Hex.
  @agent "absmartly-elixir-sdk/#{Mix.Project.config()[:version]}"

  @doc """
  The value sent as the `X-Agent` header: `"absmartly-elixir-sdk/<version>"`.
  """
  def agent, do: @agent

  @doc """
  Fetch context data from API endpoint.

  Implements retry logic:
  - Retry on network errors and 5xx status codes
  - Don't retry on 4xx status codes
  - Exponential backoff: 50ms × 2^attempt
  """
  def fetch_context(
        endpoint,
        api_key,
        application,
        environment,
        retries \\ 3,
        timeout \\ @default_timeout,
        application_version \\ nil
      ) do
    url = "#{endpoint}/context"

    headers =
      build_headers(api_key, application, environment, application_version) ++
        [{"Accept-Encoding", accept_encoding(brotli_available?())}]

    query_params = %{
      "application" => application,
      "environment" => environment
    }

    request_fn = fn ->
      query_string = URI.encode_query(query_params)
      full_url = "#{url}?#{query_string}"
      HTTPoison.get(full_url, headers, request_options(timeout))
    end

    case with_retry(request_fn, retries, 0, &decode_content/1) do
      {:ok, body} ->
        case ABSmartly.Switchback.Json.decode(body) do
          {:ok, data} -> {:ok, data}
          {:error, _} -> {:error, "Invalid JSON response"}
        end

      error ->
        error
    end
  end

  @doc false
  # The context GET's Accept-Encoding: br is listed only when its decoder is
  # available.
  def accept_encoding(true = _brotli?), do: "br, gzip"
  def accept_encoding(false), do: "gzip"

  @doc false
  def brotli_available?, do: Code.ensure_loaded?(:brotli_nif)

  # Decodes a context response by its Content-Encoding. A body without one, or
  # with `identity` or a coding the SDK does not decode, is used as it is, as
  # before; a gzip or br body that cannot be decoded is reported as an invalid
  # response, as an undecodable body was before.
  defp decode_content(%HTTPoison.Response{headers: headers, body: body}) do
    codings =
      for {name, value} <- headers,
          String.downcase(name) == "content-encoding",
          coding <- String.split(value, ","),
          coding = coding |> String.trim() |> String.downcase(),
          coding not in ["", "identity"],
          do: coding

    # Codings are listed in the order they were applied, so undo them last first.
    Enum.reduce_while(Enum.reverse(codings), {:ok, body}, fn coding, {:ok, data} ->
      case decode_coding(coding, data) do
        {:ok, decoded} -> {:cont, {:ok, decoded}}
        :error -> {:halt, {:error, "Invalid JSON response"}}
      end
    end)
  end

  defp decode_coding(coding, data) when coding in ["gzip", "x-gzip"], do: gunzip(data)

  defp decode_coding("br", data),
    do: if(brotli_available?(), do: unbrotli(data), else: {:ok, data})

  defp decode_coding(_coding, data), do: {:ok, data}

  @doc false
  def gunzip(data, max \\ @max_decoded_size) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 31)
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

  @doc false
  # The decoder takes the body in slices, so the output is checked against
  # `max` as it grows.
  def unbrotli(data, max \\ @max_decoded_size) do
    unbrotli(:brotli_decoder.new(), data, [], 0, max)
  rescue
    ErlangError -> :error
  end

  @brotli_slice 16 * 1024

  defp unbrotli(decoder, data, acc, size, max) do
    {slice, rest} =
      if byte_size(data) > @brotli_slice,
        do: :erlang.split_binary(data, @brotli_slice),
        else: {data, <<>>}

    case :brotli_decoder.stream(decoder, slice) do
      {status, out} when status in [:ok, :more] ->
        size = size + byte_size(out)

        cond do
          size > max -> :error
          status == :ok and rest == <<>> -> {:ok, IO.iodata_to_binary([acc | out])}
          status == :more and rest != <<>> -> unbrotli(decoder, rest, [acc | out], size, max)
          true -> :error
        end

      _error ->
        :error
    end
  end

  @doc """
  Publish events to API endpoint.
  """
  def publish_events(
        endpoint,
        api_key,
        application,
        environment,
        events,
        retries \\ 3,
        timeout \\ @default_timeout,
        application_version \\ nil
      ) do
    url = "#{endpoint}/context"
    headers = build_headers(api_key, application, environment, application_version)

    case Jason.encode(events) do
      {:ok, body} ->
        request_fn = fn ->
          HTTPoison.put(url, body, headers, request_options(timeout))
        end

        case with_retry(request_fn, retries) do
          {:ok, _body} -> :ok
          error -> error
        end

      # The message can quote the offending value, a goal property for example,
      # so it is returned to the caller but not logged.
      {:error, %Jason.EncodeError{} = error} ->
        Logger.error("Failed to encode events as JSON")
        {:error, "Failed to encode events: #{Exception.message(error)}"}
    end
  end

  # Direct (unpooled) connections: the SDK makes few requests, and tasks that are
  # cancelled mid-request (shutdown, publish deadline) must not leak slots in
  # Hackney's shared pool / per-host load regulation, which surfaces as spurious
  # :checkout_timeout errors. Redirects are deliberately not followed (a
  # redirected event PUT must never be acknowledged).
  defp request_options(timeout) do
    [timeout: timeout, recv_timeout: timeout, hackney: [pool: false]]
  end

  @doc """
  The `X-Application-Version` header value for a configured application
  version. The collector reads the header as a 64-bit integer and rejects
  anything else, so, as in the Java and JavaScript SDKs, only a whole number
  of 1 to 18 digits (a non-negative integer, or a string of ASCII digits,
  ignoring surrounding whitespace) is sent; anything else, such as
  `"1.2.3"`, and `nil` give `"0"`.
  """
  def application_version_header(version) when is_integer(version),
    do: application_version_header(Integer.to_string(version))

  def application_version_header(version) when is_binary(version) do
    trimmed = String.trim(version)
    if trimmed =~ ~r/\A[0-9]{1,18}\z/, do: trimmed, else: "0"
  end

  def application_version_header(_version), do: "0"

  defp build_headers(api_key, application, environment, application_version) do
    [
      {"X-API-Key", api_key},
      {"X-Application", application},
      {"X-Environment", environment},
      {"X-Application-Version", application_version_header(application_version)},
      {"X-Agent", @agent},
      {"Content-Type", "application/json"}
    ]
  end

  defp with_retry(request_fn, max_retries, attempt \\ 0, decode \\ &{:ok, &1.body})

  defp with_retry(request_fn, max_retries, attempt, decode) when max_retries > 10 do
    with_retry(request_fn, 10, attempt, decode)
  end

  defp with_retry(request_fn, max_retries, attempt, decode) do
    case request_fn.() do
      {:ok, %HTTPoison.Response{status_code: status} = response}
      when status >= 200 and status < 300 ->
        decode.(response)

      {:ok, %HTTPoison.Response{status_code: status}} when status >= 300 and status < 400 ->
        Logger.warning("Redirect received: #{status}")
        {:error, "Redirect received: #{status}"}

      {:ok, %HTTPoison.Response{status_code: status}} when status >= 400 and status < 500 ->
        Logger.error("Client error: #{status}")
        {:error, "Client error: #{status}"}

      {:ok, %HTTPoison.Response{status_code: status}} when status >= 500 ->
        retry_or_fail(request_fn, max_retries, attempt, decode, "Server error: #{status}")

      {:error, %HTTPoison.Error{reason: reason}} ->
        sanitized_reason = sanitize_error(reason)

        retry_or_fail(
          request_fn,
          max_retries,
          attempt,
          decode,
          "Network error: #{inspect(sanitized_reason)}"
        )
    end
  end

  @doc false
  def retry_backoff(attempt) do
    Application.get_env(:absmartly, :retry_backoff_base, 50) * Integer.pow(2, attempt)
  end

  @doc false
  def request_deadline(timeout, retries) do
    retries = min(retries, 10)

    backoff =
      if retries > 0,
        do: Enum.sum(for attempt <- 0..(retries - 1), do: round(retry_backoff(attempt))),
        else: 0

    (retries + 1) * 2 * timeout + backoff + 1_000
  end

  defp retry_or_fail(request_fn, max_retries, attempt, decode, error_msg) do
    if attempt < max_retries do
      backoff = retry_backoff(attempt)

      Logger.info(
        "Retrying request after #{round(backoff)}ms (attempt #{attempt + 1}/#{max_retries})"
      )

      Process.sleep(round(backoff))
      with_retry(request_fn, max_retries, attempt + 1, decode)
    else
      Logger.error(error_msg)
      {:error, error_msg}
    end
  end

  defp sanitize_error(%{headers: _headers} = map) do
    Map.drop(map, [:headers])
  end

  defp sanitize_error(other), do: other
end
