defmodule ABSmartly.HTTPIntegrationTest do
  @moduledoc """
  Hermetic local-HTTP-server integration test.

  Drives the PUBLIC SDK surface (`ABSmartly.SDK.create_context/3` ->
  `Context.treatment/2` -> `Context.track/3` -> `Context.publish/1`) so that the
  REAL HTTPoison-backed `ABSmartly.HTTP.Client` performs an actual
  `GET /context` and `PUT /context` against a local loopback server, and asserts
  the documented ABsmartly collector wire contract:

    GET  <endpoint>/context  with ?application=&environment=  (drives ready)
    PUT  <endpoint>/context  with X-API-Key / X-Application / X-Environment /
                             X-Application-Version / X-Agent / Content-Type and a
                             body containing hashed / units / publishedAt.

  The server is a tiny `:gen_tcp` HTTP/1.1 implementation bound to an ephemeral
  loopback port, so the test stays hermetic with no extra dependency and no live
  backend.
  """
  use ExUnit.Case, async: false

  alias ABSmartly.{Context, SDK, Types}

  @get_body Jason.encode!(%{
              "experiments" => [
                %{
                  "id" => 1,
                  "name" => "exp_test_ab",
                  "iteration" => 1,
                  "unitType" => "session_id",
                  "seedHi" => 3_603_515,
                  "seedLo" => 233_373_850,
                  "split" => [0.5, 0.5],
                  "trafficSeedHi" => 449_867_249,
                  "trafficSeedLo" => 455_443_629,
                  "trafficSplit" => [0.0, 1.0],
                  "fullOnVariant" => 0,
                  "applications" => [%{"name" => "website"}],
                  "variants" => [
                    %{"name" => "A", "config" => nil},
                    %{"name" => "B", "config" => "{\"banner.border\":1}"}
                  ],
                  "audience" => nil,
                  "customFieldValues" => nil
                }
              ]
            })

  # The X-Agent patterns of cross-SDK scenarios 320 (GET) and 321 (PUT).
  @fixture Path.expand("../fixtures/cross_sdk_scenarios.json", __DIR__)
  @external_resource @fixture
  @x_agent_patterns @fixture
                    |> File.read!()
                    |> Jason.decode!()
                    |> Map.fetch!("scenarios")
                    |> Enum.flat_map(& &1["steps"])
                    |> Enum.filter(&(&1["action"] == "capturedRequests"))
                    |> Map.new(
                      &{&1["params"]["method"],
                       String.replace(
                         &1["expect"]["headerPatterns"]["X-Agent"],
                         "{lang}",
                         "elixir"
                       )}
                    )

  setup context do
    {:ok, server} = start_server(Map.get(context, :get_body, @get_body))
    on_exit(fn -> stop_server(server) end)
    {:ok, server: server}
  end

  test "application_version_header/1 sends only a whole number of 1 to 18 digits" do
    for {version, expected} <- [
          {"1", "1"},
          {"0", "0"},
          {" 42 ", "42"},
          {"007", "007"},
          {String.duplicate("9", 18), String.duplicate("9", 18)},
          {String.duplicate("9", 19), "0"},
          {123_456_789_012_345_678, "123456789012345678"},
          {1_234_567_890_123_456_789, "0"},
          {-1, "0"},
          {"-1", "0"},
          {"+1", "0"},
          {"1.2.3", "0"},
          {"1.0", "0"},
          {"", "0"},
          {"١٢", "0"},
          {1.0, "0"},
          {nil, "0"},
          {:v1, "0"}
        ] do
      assert ABSmartly.HTTP.Client.application_version_header(version) == expected,
             inspect(version)
    end
  end

  # As in the Java and JavaScript SDKs: the configured application version is
  # sent on the context GET, a refresh GET and the publish PUT when it is a
  # whole number of 1 to 18 digits; otherwise the header is "0".
  test "the application_version option sets X-Application-Version", %{server: server} do
    endpoint = "http://127.0.0.1:#{server.port}"

    for {version, expected} <- [{"1234", "1234"}, {42, "42"}, {"1.2.3", "0"}, {nil, "0"}] do
      {:ok, sdk} =
        SDK.new(
          endpoint: endpoint,
          api_key: "test-api-key",
          application: "website",
          environment: "test",
          retries: 0,
          application_version: version
        )

      {:ok, ctx} = SDK.create_context(sdk, %{"session_id" => "u1"})
      assert Context.treatment(ctx, "exp_test_ab") in 0..1
      :ok = Context.refresh(ctx)
      :ok = Context.publish(ctx)

      requests = collect_requests(3, [])
      assert Enum.map(requests, & &1.method) |> Enum.sort() == ["GET", "GET", "PUT"]

      for request <- requests,
          do: assert(header(request, "x-application-version") == expected, inspect(version))

      GenServer.stop(ctx)
    end
  end

  # A config built by hand as in 1.0.0 (a plain map without the new key)
  # still creates a context and sends version 0.
  test "a hand-built config without application_version still fetches", %{server: server} do
    config =
      %Types.SDKConfig{
        endpoint: "http://127.0.0.1:#{server.port}",
        api_key: "test-api-key",
        application: "website",
        environment: "test",
        retries: 0
      }
      |> Map.from_struct()
      |> Map.delete(:application_version)

    {:ok, ctx} = SDK.create_context(%SDK{config: config}, %{"session_id" => "u1"})
    assert Context.treatment(ctx, "exp_test_ab") in 0..1
    [get] = collect_requests(1, [])
    assert header(get, "x-application-version") == "0"
    GenServer.stop(ctx)
  end

  test "real HTTP client hits local server with the wire contract", %{server: server} do
    endpoint = "http://127.0.0.1:#{server.port}"

    {:ok, sdk} =
      SDK.new(
        endpoint: endpoint,
        api_key: "test-api-key",
        application: "website",
        environment: "test",
        retries: 0
      )

    {:ok, ctx} =
      SDK.create_context(sdk, %{
        "session_id" => "e791e240fcd3df7d238cfc285f475e8152fcc0ec"
      })

    assert Context.treatment(ctx, "exp_test_ab") in 0..1
    Context.track(ctx, "payment", %{"amount" => 1000})

    Context.publish(ctx)

    requests = collect_requests(2, [])
    assert length(requests) == 2

    get = Enum.find(requests, &(&1.method == "GET"))
    put = Enum.find(requests, &(&1.method == "PUT"))

    assert get
    assert get.path == "/context"
    assert header(get, "x-agent") == "absmartly-elixir-sdk/#{Mix.Project.config()[:version]}"
    assert get.query =~ "application=website"
    assert get.query =~ "environment=test"

    assert put
    assert put.path == "/context"
    refute put.path =~ "?"

    # Required auth / identity headers (exact names per the wire contract).
    assert header(put, "x-api-key") == "test-api-key"
    assert header(put, "x-application") == "website"
    assert header(put, "x-environment") == "test"
    assert header(put, "x-application-version") == "0"
    assert header(put, "x-agent") == "absmartly-elixir-sdk/#{Mix.Project.config()[:version]}"
    assert header(put, "content-type") =~ "application/json"

    assert map_size(@x_agent_patterns) == 2

    for request <- [get, put] do
      pattern = Regex.compile!(Map.fetch!(@x_agent_patterns, request.method))
      assert header(request, "x-agent") =~ pattern
    end

    body = Jason.decode!(put.body)
    assert body["hashed"] == true
    assert is_list(body["units"])
    assert length(body["units"]) >= 1
    assert is_integer(body["publishedAt"]) and body["publishedAt"] > 0
    # We tracked a goal, so goals must be present and non-empty.
    assert is_list(body["goals"])
    assert length(body["goals"]) >= 1
    assert hd(body["goals"])["name"] == "payment"
  end

  @holdout_get_body @get_body
                    |> Jason.decode!()
                    |> update_in(["experiments", Access.at(0)], &Map.put(&1, "holdoutIds", [11]))
                    |> Map.put("holdouts", [
                      %{
                        "id" => 11,
                        "name" => "holdout_all",
                        "iteration" => 1,
                        "unitType" => "session_id",
                        "seedHi" => 13,
                        "seedLo" => 111,
                        "split" => [1.0, 0.0],
                        "futureField" => %{"x" => [1]}
                      }
                    ])
                    |> Jason.encode!()

  @units %{"session_id" => "e791e240fcd3df7d238cfc285f475e8152fcc0ec"}

  # A switchback whose switchbackClusters lists user_id before session_id
  # (not the alphabetical order a map would give). Both units read the same
  # cluster value, so the first declared one, user_id, serves. Its 400,000-
  # hour period from 1978-05-15T08:00Z keeps "now" in period 1 until 2069.
  @switchback_get_body ~s({"experiments":[{"id":7,"name":"exp_sb","iteration":1,"unitType":"session_id",) <>
                         ~s("seedHi":-5,"seedLo":-7,"split":[0.34,0.33,0.33],"trafficSeedHi":1,"trafficSeedLo":2,) <>
                         ~s("trafficSplit":[0,1],"fullOnVariant":0,"applications":[{"name":"website"}],) <>
                         ~s("variants":[{"name":"A","config":null},{"name":"B","config":null},{"name":"C","config":null}],) <>
                         ~s("randomizationType":"switchback","switchbackClusters":{"user_id":"profile/city",) <>
                         ~s("session_id":"city"},"switchbackStartAt":263980800000,"switchbackPeriodMs":1440000000000}]})

  defp assert_switchback_served_in_declared_order(ctx) do
    seed = Bitwise.bor(Bitwise.bsl(-5, 32), Bitwise.band(-7, 0xFFFFFFFF))
    :ok = Context.set_attribute(ctx, "city", "Lisboa")
    :ok = Context.set_attribute(ctx, "profile", %{"city" => "Lisboa"})

    assert Context.treatment(ctx, "exp_sb") ==
             ABSmartly.Switchback.Assigner.assign("Lisboa", 1, seed, 3)

    assert [%{name: "exp_sb", unit: "user_id", eligible: true}] = :sys.get_state(ctx).exposures
  end

  @switchback_units %{"session_id" => "s-1", "user_id" => "u-1"}

  @tag get_body: @switchback_get_body
  test "create_context keeps the fetched switchbackClusters order", %{server: server} do
    {:ok, ctx} = SDK.create_context(holdout_sdk(server), @switchback_units)
    assert_switchback_served_in_declared_order(ctx)
  end

  @tag get_body: @switchback_get_body
  test "create_context_async keeps the fetched switchbackClusters order", %{server: server} do
    {:ok, ctx} = SDK.create_context_async(holdout_sdk(server), @switchback_units)
    assert :ok = Context.wait_until_ready(ctx)
    assert_switchback_served_in_declared_order(ctx)
  end

  @tag get_body: @switchback_get_body
  test "refresh/1 keeps the fetched switchbackClusters order", %{server: server} do
    {:ok, ctx} =
      SDK.create_context_with(holdout_sdk(server), @switchback_units, %Types.ContextData{})

    assert :ok = Context.refresh(ctx)
    assert_switchback_served_in_declared_order(ctx)
  end

  defp holdout_sdk(server) do
    SDK.new(
      endpoint: "http://127.0.0.1:#{server.port}",
      api_key: "test-api-key",
      application: "website",
      environment: "test",
      retries: 0
    )
  end

  defp assert_held_out(ctx) do
    assert Context.treatment(ctx, "exp_test_ab") == 0
    assert Context.pending(ctx) == 1

    assert [%{id: 11, name: "holdout_all", variant: 0, unit: "session_id"}] =
             :sys.get_state(ctx).exposures
  end

  @tag get_body: @holdout_get_body
  test "create_context installs the fetched holdouts", %{server: server} do
    {:ok, ctx} = SDK.create_context(holdout_sdk(server), @units)
    assert_held_out(ctx)
  end

  @tag get_body: @holdout_get_body
  test "create_context_async installs the fetched holdouts", %{server: server} do
    {:ok, ctx} = SDK.create_context_async(holdout_sdk(server), @units)
    assert :ok = Context.wait_until_ready(ctx)
    assert_held_out(ctx)
  end

  @tag get_body: @holdout_get_body
  test "refresh/1 installs the fetched holdouts", %{server: server} do
    data = Types.ContextData.from_map(Jason.decode!(@get_body))
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, data)

    assert Context.peek(ctx, "exp_test_ab") == 1
    assert :ok = Context.refresh(ctx)
    assert_held_out(ctx)
  end

  # ---------------------------------------------------------------------------
  # Tiny hermetic HTTP/1.1 server over :gen_tcp.
  # ---------------------------------------------------------------------------

  defp start_server(get_body) do
    test_pid = self()

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)

    acceptor =
      spawn_link(fn -> accept_loop(listen, test_pid, get_body) end)

    {:ok, %{listen: listen, port: port, acceptor: acceptor}}
  end

  defp stop_server(%{listen: listen}) do
    :gen_tcp.close(listen)
  end

  defp accept_loop(listen, test_pid, get_body) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        handle_connection(socket, test_pid, get_body)
        accept_loop(listen, test_pid, get_body)

      {:error, :closed} ->
        :ok

      {:error, _other} ->
        :ok
    end
  end

  defp handle_connection(socket, test_pid, get_body) do
    request = read_request(socket, "")
    send(test_pid, {:request, request})

    body =
      case request.method do
        "GET" -> get_body
        _ -> "{}"
      end

    response =
      "HTTP/1.1 200 OK\r\n" <>
        "Content-Type: application/json\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <> body

    :gen_tcp.send(socket, response)
    :gen_tcp.close(socket)
  end

  # Read until full headers are present, then read Content-Length bytes of body.
  defp read_request(socket, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        {method, path, query, headers} = parse_head(head)
        content_length = header_value(headers, "content-length")
        body = read_body(socket, rest, content_length)
        %{method: method, path: path, query: query, headers: headers, body: body}

      [_partial] ->
        {:ok, chunk} = :gen_tcp.recv(socket, 0, 5000)
        read_request(socket, acc <> chunk)
    end
  end

  defp read_body(_socket, rest, 0), do: rest

  defp read_body(socket, rest, content_length) do
    if byte_size(rest) >= content_length do
      rest
    else
      {:ok, chunk} = :gen_tcp.recv(socket, 0, 5000)
      read_body(socket, rest <> chunk, content_length)
    end
  end

  defp parse_head(head) do
    [request_line | header_lines] = String.split(head, "\r\n")
    [method, target | _] = String.split(request_line, " ")

    {path, query} =
      case String.split(target, "?", parts: 2) do
        [p, q] -> {p, q}
        [p] -> {p, ""}
      end

    headers =
      header_lines
      |> Enum.map(fn line ->
        case String.split(line, ":", parts: 2) do
          [name, value] -> {String.downcase(String.trim(name)), String.trim(value)}
          _ -> nil
        end
      end)
      |> Enum.reject(&is_nil/1)

    {method, path, query, headers}
  end

  defp header_value(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, value} -> String.to_integer(value)
      nil -> 0
    end
  end

  defp header(request, name) do
    case List.keyfind(request.headers, name, 0) do
      {_, value} -> value
      nil -> nil
    end
  end

  # Collect up to `n` recorded requests (with a generous timeout).
  defp collect_requests(0, acc), do: Enum.reverse(acc)

  defp collect_requests(n, acc) do
    receive do
      {:request, request} -> collect_requests(n - 1, [request | acc])
    after
      5000 -> Enum.reverse(acc)
    end
  end
end
