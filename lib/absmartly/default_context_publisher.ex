defmodule ABSmartly.DefaultContextPublisher do
  @moduledoc """
  Default implementation of ContextPublisher that sends events via HTTP.
  """

  @behaviour ABSmartly.ContextPublisher

  alias ABSmartly.HTTP

  @impl ABSmartly.ContextPublisher
  def publish(endpoint, api_key, application, environment, event_map, retries) do
    HTTP.Client.publish_events(endpoint, api_key, application, environment, event_map, retries)
  end

  @doc """
  Like `publish/6` but also applies the SDK request timeout (ms) to each HTTP request.
  """
  def publish(endpoint, api_key, application, environment, event_map, retries, timeout) do
    HTTP.Client.publish_events(
      endpoint,
      api_key,
      application,
      environment,
      event_map,
      retries,
      timeout
    )
  end

  @doc """
  Like `publish/7` but also sends the configured application version (see
  `ABSmartly.HTTP.Client.application_version_header/1`).
  """
  def publish(
        endpoint,
        api_key,
        application,
        environment,
        event_map,
        retries,
        timeout,
        application_version
      ) do
    HTTP.Client.publish_events(
      endpoint,
      api_key,
      application,
      environment,
      event_map,
      retries,
      timeout,
      application_version
    )
  end
end
