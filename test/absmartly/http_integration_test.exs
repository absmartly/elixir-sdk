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
    {:ok, server} =
      start_server(Map.get(context, :get_body, @get_body), Map.get(context, :responses, []))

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

  @mib 1024 * 1024

  @tag responses: [401, 401, 401]
  test "a retained queue drains in bounded UTF-8 requests after an outage", %{server: server} do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    value = String.duplicate("🧪", 925_000)

    for i <- 1..3 do
      :ok = Context.track(ctx, "g#{i}", %{"value" => value})
      assert {:error, "Client error: 401"} = Context.publish(ctx)
      assert Context.pending(ctx) == i
    end

    :ok = Context.track(ctx, "g4", %{"value" => value})
    assert :ok = Context.publish(ctx)
    assert Context.pending(ctx) == 0
    requests = collect_requests(5, [])
    sizes = Enum.map(requests, &byte_size(&1.body))
    assert Enum.max(sizes) <= 9 * @mib
    assert Enum.map(requests, &names/1) == [~w(g1), ~w(g1 g2), ~w(g1 g2), ~w(g1 g2), ~w(g3 g4)]
    GenServer.stop(ctx)
  end

  test "unit fanout limits mixed requests and preserves order", %{server: server} do
    {:ok, ctx} =
      SDK.create_context_with(holdout_sdk(server), @switchback_units, %Types.ContextData{})

    Context.treatment(ctx, "exp")
    for i <- 1..4500, do: :ok = Context.track(ctx, "g#{i}")
    assert :ok = Context.publish(ctx)
    [first, second] = collect_requests(2, [])
    assert names(first) == ["exp" | Enum.map(1..4499, &"g#{&1}")]
    assert names(second) == ["g4500"]
    assert Context.pending(ctx) == 0
    GenServer.stop(ctx)
  end

  test "an exact 10 MiB event passes, a larger one stays queued and a later goal drains", %{
    server: server
  } do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    :ok = Context.set_attribute(ctx, "escaped", "🧪\n")
    :ok = Context.track(ctx, "size", %{"text" => ""})
    :ok = Context.publish(ctx)
    [empty] = collect_requests(1, [])
    data = String.duplicate("x", 10 * @mib - byte_size(empty.body))
    :ok = Context.track(ctx, "size", %{"text" => data})
    :ok = Context.track(ctx, "over", %{"text" => data <> "x"})
    :ok = Context.track(ctx, "last")
    assert {:error, "Event exceeds the collector size limit"} = Context.publish(ctx)
    assert Context.pending(ctx) == 1
    [exact, last] = collect_requests(2, [])
    assert byte_size(exact.body) == 10 * @mib
    assert names(exact) == ["size"]
    assert names(last) == ["last"]
    assert {:error, {:disposed_unpublished, _}} = Context.dispose(ctx, attempts: 1)
    refute_received {:request, _}
  end

  @tag responses: [413, 200, :pause]
  test "after a split, only unconfirmed events and concurrent tracking are retried", %{
    server: server
  } do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    Context.treatment(ctx, "exp")
    for goal <- ~w(a b c), do: :ok = Context.track(ctx, goal)
    publish = Task.async(fn -> Context.publish(ctx) end)
    assert Enum.map(collect_requests(3, []), &names/1) == [~w(exp a b c), ~w(exp a), ~w(b c)]
    track = :gen_server.send_request(ctx, {:track, "during", nil})
    send(server.acceptor, {:respond, 401})
    assert {:error, "Client error: 401"} = Task.await(publish)
    assert {:reply, :ok} = :gen_server.wait_response(track, 5000)
    assert Context.pending(ctx) == 3
    assert :ok = Context.finalize(ctx)
    assert Context.pending(ctx) == 0
    [retry] = collect_requests(1, [])
    assert names(retry) == ~w(b c during)
    GenServer.stop(ctx)
  end

  @tag responses: [413, 200, :pause]
  test "shutdown during publish only republishes the unconfirmed goal", %{server: server} do
    assert_shutdown_retry(server, :publish)
  end

  @tag responses: [413, 200, :pause]
  test "shutdown during finalize only republishes the unconfirmed goal", %{server: server} do
    assert_shutdown_retry(server, :finalize)
  end

  defp assert_shutdown_retry(server, operation) do
    {:ok, sdk} = holdout_sdk(server)

    {:ok, ctx} =
      Context.start_link(sdk.config, %Types.ContextData{}, %Types.ContextConfig{units: @units})

    Process.unlink(ctx)
    monitor = Process.monitor(ctx)
    for goal <- ~w(a b), do: :ok = Context.track(ctx, goal)
    request = :gen_server.send_request(ctx, operation)
    assert Enum.map(collect_requests(3, []), &names/1) == [~w(a b), ~w(a), ~w(b)]
    Process.exit(ctx, :shutdown)
    send(server.acceptor, {:respond, 401})
    assert_receive {:DOWN, ^monitor, :process, ^ctx, :shutdown}, 5000
    assert {:error, {:shutdown, ^ctx}} = :gen_server.wait_response(request, 5000)
    assert_received {:request, retry}
    assert names(retry) == ["b"]
    refute_received {:request, _}
  end

  test "oversized shared attributes leave the queue intact without a PUT", %{server: server} do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    :ok = Context.set_attribute(ctx, "oversized", String.duplicate("x", 10 * @mib))
    :ok = Context.track(ctx, "a")
    assert {:error, "Publish metadata exceeds the collector size limit"} = Context.publish(ctx)
    assert Context.pending(ctx) == 1
    refute_received {:request, _}
    assert {:error, {:disposed_unpublished, _}} = Context.dispose(ctx, attempts: 1)
  end

  @tag responses: [413, 413, 200, 413, 200]
  test "a rejected singleton does not block the next event or seal the context", %{server: server} do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    for goal <- ~w(a b c d), do: :ok = Context.track(ctx, goal)
    assert {:error, "Client error: 413"} = Context.finalize(ctx)
    refute Context.is_finalized?(ctx)
    assert Context.pending(ctx) == 1
    assert :ok = Context.finalize(ctx)

    assert Enum.map(collect_requests(6, []), &names/1) == [
             ~w(a b c d),
             ~w(a b),
             ~w(a),
             ~w(b),
             ~w(c),
             ~w(d)
           ]

    assert_received {:request, retry}
    assert names(retry) == ["b"]
    assert Context.pending(ctx) == 0
    GenServer.stop(ctx)
  end

  @tag responses: [413, 413, 413, 413, 401, 200, 413, 413, 413]
  test "two rejected singletons defer to the untouched tail and new arrivals across failures", %{
    server: server
  } do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    Context.treatment(ctx, "exp")
    for goal <- ~w(b c d), do: :ok = Context.track(ctx, goal)
    assert {:error, "Client error: 413"} = Context.publish(ctx)
    assert Context.pending(ctx) == 4

    assert Enum.map(collect_requests(4, []), &names/1) == [
             ~w(exp b c d),
             ~w(exp b),
             ~w(exp),
             ~w(b)
           ]

    refute_received {:request, _}
    assert {:error, "Client error: 401"} = Context.publish(ctx)
    assert_received {:request, retry}
    assert names(retry) == ~w(c d)
    :ok = Context.track(ctx, "later")
    assert {:error, "Client error: 413"} = Context.finalize(ctx)

    assert Enum.map(collect_requests(4, []), &names/1) == [
             ~w(c d later),
             ~w(exp b),
             ~w(exp),
             ~w(b)
           ]

    assert Context.pending(ctx) == 2
    assert :ok = Context.finalize(ctx)
    assert_received {:request, remaining}
    assert names(remaining) == ~w(exp b)
    assert Context.pending(ctx) == 0
    GenServer.stop(ctx)
  end

  @tag responses: List.duplicate(:reject_odd, 33)
  test "alternating rejections and successes cannot exhaust the queue in one recovery", %{
    server: server
  } do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    goals = Enum.map(1..1000, &Integer.to_string/1)
    for goal <- goals, do: :ok = Context.track(ctx, goal)
    assert {:error, "Client error: 413"} = Context.publish(ctx)
    attempts = collect_requests(33, [])
    assert length(attempts) == 33
    refute_received {:request, _}
    accepted = attempts |> Enum.map(&names/1) |> Enum.filter(&even_batch?/1) |> List.flatten()
    assert length(accepted) >= 2
    assert Context.pending(ctx) == 1000 - length(accepted)
    assert :ok = Context.publish(ctx)
    assert Context.pending(ctx) == 0
    [fresh, deferred] = collect_requests(2, [])
    assert Enum.sort(accepted ++ names(fresh) ++ names(deferred)) == Enum.sort(goals)
    GenServer.stop(ctx)
  end

  @tag responses: [502, 413, 502]
  test "transport retries cannot multiply the recovery budget", %{server: server} do
    sdk = SDK.with_retries(holdout_sdk(server), 1)
    {:ok, ctx} = SDK.create_context_with(sdk, @units, %Types.ContextData{})
    for goal <- ~w(a b), do: :ok = Context.track(ctx, goal)
    assert {:error, "Server error: 502"} = Context.publish(ctx)
    assert Enum.map(collect_requests(3, []), &names/1) == [~w(a b), ~w(a b), ~w(a)]
    assert Context.pending(ctx) == 2
    assert :ok = Context.publish(ctx)
    assert_received {:request, retry}
    assert names(retry) == ~w(a b)
    GenServer.stop(ctx)
  end

  test "successful batches without a 413 have no recovery cap", %{server: server} do
    units = Map.new(1..300, &{"unit#{&1}", "u"})
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), units, %Types.ContextData{})
    goals = Enum.map(1..1000, &Integer.to_string/1)
    for goal <- goals, do: :ok = Context.track(ctx, goal)
    assert :ok = Context.publish(ctx)
    assert Enum.flat_map(collect_requests(34, []), &names/1) == goals
    assert Context.pending(ctx) == 0
    GenServer.stop(ctx)
  end

  @tag responses: List.duplicate(:reject_odd, 60)
  test "an interrupted retry keeps unattempted rejects behind new goals", %{server: server} do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    for i <- 1..8, do: :ok = Context.track(ctx, Integer.to_string(i))
    assert {:error, "Client error: 413"} = Context.publish(ctx)
    assert Context.pending(ctx) == 4
    assert {:error, "Client error: 413"} = Context.publish(ctx)
    assert Context.pending(ctx) == 4
    discard_prior_requests()
    :ok = Context.track(ctx, "10")
    assert {:error, "Client error: 413"} = Context.publish(ctx)
    assert_received {:request, first}
    assert names(first) == ["10"]
    assert Context.pending(ctx) == 4
    assert {:error, {:disposed_unpublished, _}} = Context.dispose(ctx, attempts: 1)
  end

  @tag responses: List.duplicate(413, 4) ++ List.duplicate(:reject_odd, 40)
  test "a deferred goal recovers despite two permanently rejected exposures", %{server: server} do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    :ok = Context.track(ctx, "2")
    assert {:error, "Client error: 413"} = Context.publish(ctx)
    for name <- ~w(1 3), do: Context.treatment(ctx, name)
    assert_recovered_goal(ctx)
  end

  @tag responses: List.duplicate(413, 7) ++ List.duplicate(:reject_odd, 40)
  test "retries rotate past two permanently rejected goals in a deferred backlog", %{
    server: server
  } do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    for name <- ~w(1 3 2), do: :ok = Context.track(ctx, name)
    assert {:error, "Client error: 413"} = Context.publish(ctx)
    assert_recovered_goal(ctx)
  end

  @tag responses: [413 | List.duplicate(:reject_odd, 60)]
  test "a recovered goal gets a turn while fresh goals keep being rejected", %{server: server} do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    :ok = Context.track(ctx, "2")
    assert {:error, "Client error: 413"} = Context.publish(ctx)

    for i <- 2..5 do
      for goal <- [2 * i, 1, 3], do: :ok = Context.track(ctx, Integer.to_string(goal))
      assert {:error, "Client error: 413"} = Context.publish(ctx)
    end

    for name <- ~w(2 4 6 8 10), do: assert_received({:accepted, [^name]})
    refute_received {:accepted, _}
    assert Context.pending(ctx) == 8
    assert {:error, {:disposed_unpublished, _}} = Context.dispose(ctx, attempts: 1)
  end

  @tag responses: List.duplicate(:reject_odd, 40)
  test "an older rejection cannot stop finalisation before the valid tail", %{server: server} do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    :ok = Context.track(ctx, "1")
    assert {:error, "Client error: 413"} = Context.publish(ctx)
    :ok = Context.track(ctx, "3")
    for _ <- 1..50, do: :ok = Context.track(ctx, "4")
    assert {:error, "Client error: 413"} = Context.finalize(ctx)
    assert_received {:accepted, first}
    assert_received {:accepted, rest}
    assert first ++ rest == List.duplicate("4", 50)
    refute_received {:accepted, _}
    assert Context.pending(ctx) == 2
    assert {:error, {:disposed_unpublished, _}} = Context.dispose(ctx, attempts: 1)
  end

  test "a two-goal request splits one byte above 9 MiB", %{server: server} do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    :ok = Context.set_attribute(ctx, "escaped", "🧪\n")

    publish_pair = fn text ->
      :ok = Context.track(ctx, "a", %{"text" => text})
      :ok = Context.track(ctx, "b")
      assert :ok = Context.publish(ctx)
    end

    publish_pair.("")
    assert_received {:request, empty}
    data = String.duplicate("x", 9 * @mib - byte_size(empty.body))
    publish_pair.(data)
    assert_received {:request, exact}
    assert byte_size(exact.body) == 9 * @mib
    assert names(exact) == ~w(a b)
    publish_pair.(data <> "x")
    assert_received {:request, first}
    assert_received {:request, second}
    assert names(first) == ["a"]
    assert names(second) == ["b"]
    assert Context.pending(ctx) == 0
    GenServer.stop(ctx)
  end

  @tag responses: [413, 413]
  test "direct HTTP calls preserve the public 413 error", %{server: server} do
    endpoint = "http://127.0.0.1:#{server.port}"
    error = {:error, "Client error: 413"}
    assert ABSmartly.HTTP.Client.fetch_context(endpoint, "key", "app", "env") == error
    assert ABSmartly.HTTP.Client.publish_events(endpoint, "key", "app", "env", %{}) == error
  end

  @tag responses: [413, 413, 413]
  test "queue eviction keeps the remaining rejection behind fresh goals", %{server: server} do
    {:ok, ctx} = SDK.create_context_with(holdout_sdk(server), @units, %Types.ContextData{})
    for goal <- ~w(oldest remaining), do: :ok = Context.track(ctx, goal)
    assert {:error, "Client error: 413"} = Context.publish(ctx)
    assert length(collect_requests(3, [])) == 3
    for _ <- 1..9999, do: :ok = Context.track(ctx, "fresh")
    assert Context.pending(ctx) == 10_000
    assert :ok = Context.publish(ctx)
    [first, second, retry] = collect_requests(3, [])
    assert names(first) ++ names(second) == List.duplicate("fresh", 9999)
    assert names(retry) == ["remaining"]
    assert Context.pending(ctx) == 0
    GenServer.stop(ctx)
  end

  defp assert_recovered_goal(ctx) do
    assert {:error, "Client error: 413"} = Context.publish(ctx)
    assert Context.pending(ctx) == 3

    for _ <- 1..3 do
      assert {:error, "Client error: 413"} = Context.publish(ctx)
    end

    assert_received {:accepted, ["2"]}
    refute_received {:accepted, _}
    assert Context.pending(ctx) == 2
    assert {:error, {:disposed_unpublished, _}} = Context.dispose(ctx, attempts: 1)
  end

  defp even_batch?(goals), do: Enum.all?(goals, &(rem(String.to_integer(&1), 2) == 0))

  defp names(request) do
    body = Jason.decode!(request.body)
    Enum.map(body["exposures"] ++ body["goals"], & &1["name"])
  end

  # ---------------------------------------------------------------------------
  # Tiny hermetic HTTP/1.1 server over :gen_tcp.
  # ---------------------------------------------------------------------------

  defp start_server(get_body, responses) do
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
      spawn_link(fn -> accept_loop(listen, test_pid, get_body, responses) end)

    {:ok, %{listen: listen, port: port, acceptor: acceptor}}
  end

  defp stop_server(%{listen: listen}) do
    :gen_tcp.close(listen)
  end

  defp accept_loop(listen, test_pid, get_body, responses) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        {status, remaining} = List.pop_at(responses, 0, 200)
        handle_connection(socket, test_pid, get_body, status)
        accept_loop(listen, test_pid, get_body, remaining)

      {:error, :closed} ->
        :ok

      {:error, _other} ->
        :ok
    end
  end

  defp handle_connection(socket, test_pid, get_body, status) do
    request = read_request(socket, "")
    send(test_pid, {:request, request})

    status =
      cond do
        byte_size(request.body) > 10 * @mib ->
          413

        status == :reject_odd ->
          goals = names(request)

          if even_batch?(goals) do
            send(test_pid, {:accepted, goals})
            200
          else
            413
          end

        status == :pause ->
          receive do
            {:respond, code} -> code
          after
            5000 -> 500
          end

        true ->
          status
      end

    body =
      case {request.method, status} do
        {"GET", _} -> get_body
        {_, 413} -> "<html>too large</html>"
        _ -> "{}"
      end

    response =
      "HTTP/1.1 #{status} Response\r\n" <>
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

  defp discard_prior_requests do
    receive do
      {:request, _} -> discard_prior_requests()
    after
      0 -> :ok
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
