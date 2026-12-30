defmodule ABSmartly.HTTP.Client do
  @moduledoc """
  HTTP client for ABSmartly API with retry logic.

  """

  require Logger

  @default_timeout 30_000

  alias ABSmartly.HTTP.ContentDecoding

  # "<name>/<version>", e.g. "absmartly-elixir-sdk/1.1.1", so the collector can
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
        [{"Accept-Encoding", ContentDecoding.accept_encoding()}]

    query_params = %{
      "application" => application,
      "environment" => environment
    }

    request_fn = fn ->
      query_string = URI.encode_query(query_params)
      full_url = "#{url}?#{query_string}"
      HTTPoison.get(full_url, headers, request_options(timeout))
    end

    with {:ok, response} <- with_retry(request_fn, retries),
         {:ok, body} <- ContentDecoding.decode(response) do
      case ABSmartly.Switchback.Json.decode(body) do
        {:ok, data} -> {:ok, data}
        {:error, _} -> {:error, "Invalid JSON response"}
      end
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
    headers = build_headers(api_key, application, environment, application_version)

    case Jason.encode(events) do
      {:ok, body} ->
        case put(endpoint, headers, body, retries, timeout) do
          :too_large -> {:error, "Client error: 413"}
          result -> result
        end

      # The message can quote the offending value, a goal property for example,
      # so it is returned to the caller but not logged.
      {:error, %Jason.EncodeError{} = error} ->
        Logger.error("Failed to encode events as JSON")
        {:error, "Failed to encode events: #{Exception.message(error)}"}
    end
  end

  @doc false
  def publish_batches(config, events, deferred, progress) do
    headers =
      build_headers(
        config.api_key,
        config.application,
        config.environment,
        Map.get(config, :application_version)
      )

    publish = fn body, recovering ->
      retries = if recovering, do: 0, else: config.retries
      put(config.endpoint, headers, body, retries, config.timeout)
    end

    ABSmartly.PublishBatches.run(events, deferred, publish, progress)
  end

  defp put(endpoint, headers, body, retries, timeout) do
    request = fn ->
      HTTPoison.put("#{endpoint}/context", body, headers, request_options(timeout))
    end

    case with_retry(request, retries, 0) do
      {:ok, _response} -> :ok
      error -> error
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

  defp with_retry(request_fn, max_retries) do
    case with_retry(request_fn, max_retries, 0) do
      :too_large -> {:error, "Client error: 413"}
      result -> result
    end
  end

  defp with_retry(request_fn, max_retries, attempt) when max_retries > 10 do
    with_retry(request_fn, 10, attempt)
  end

  defp with_retry(request_fn, max_retries, attempt) do
    case request_fn.() do
      {:ok, %HTTPoison.Response{status_code: status} = response}
      when status >= 200 and status < 300 ->
        {:ok, response}

      {:ok, %HTTPoison.Response{status_code: status}} when status >= 300 and status < 400 ->
        Logger.warning("Redirect received: #{status}")
        {:error, "Redirect received: #{status}"}

      {:ok, %HTTPoison.Response{status_code: 413}} ->
        Logger.error("Client error: 413")
        :too_large

      {:ok, %HTTPoison.Response{status_code: status}} when status >= 400 and status < 500 ->
        Logger.error("Client error: #{status}")
        {:error, "Client error: #{status}"}

      {:ok, %HTTPoison.Response{status_code: status}} when status >= 500 ->
        retry_or_fail(request_fn, max_retries, attempt, "Server error: #{status}")

      {:error, %HTTPoison.Error{reason: reason}} ->
        sanitized_reason = sanitize_error(reason)

        retry_or_fail(
          request_fn,
          max_retries,
          attempt,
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

  defp retry_or_fail(request_fn, max_retries, attempt, error_msg) do
    if attempt < max_retries do
      backoff = retry_backoff(attempt)

      Logger.info(
        "Retrying request after #{round(backoff)}ms (attempt #{attempt + 1}/#{max_retries})"
      )

      Process.sleep(round(backoff))
      with_retry(request_fn, max_retries, attempt + 1)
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
