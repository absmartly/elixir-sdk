defmodule ABSmartly.FailureSemanticsTest do
  @moduledoc """
  A failed publish must not lose pending events, and a failed load must be
  reported through the `:error` event.

  Cross-SDK scenarios: 193 (publish failure keeps pending events) and 200
  (a failed context load emits an `error` event).
  """

  use ExUnit.Case, async: true

  alias ABSmartly.{Context, Types}
  alias ABSmartly.Test.ScriptedPublisher

  @units %{"session_id" => "e791e240fcd3df7d238cfc285f475e8152fcc0ec"}

  @context_data %{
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
          %{"name" => "B", "config" => nil}
        ],
        "audience" => nil,
        "customFieldValues" => nil
      }
    ]
  }

  defp event_recorder do
    test_pid = self()
    fn type, data -> send(test_pid, {:context_event, type, data}) end
  end

  defp sdk_config(endpoint) do
    %Types.SDKConfig{
      endpoint: endpoint,
      api_key: "test-api-key",
      application: "website",
      environment: "development",
      publisher: ScriptedPublisher
    }
  end

  defp context_config do
    %Types.ContextConfig{
      units: @units,
      overrides: %{},
      custom_assignments: %{},
      event_handler: event_recorder()
    }
  end

  defp start_context(publisher_script) do
    endpoint = ScriptedPublisher.start(publisher_script)
    data = Types.ContextData.from_map(@context_data)
    {:ok, ctx} = Context.start_link(sdk_config(endpoint), data, context_config())
    assert_received {:context_event, :ready, _}
    {ctx, endpoint}
  end

  # Handlers run in the logging process before its reply, so no wait.
  defp collect_probe_messages(acc) do
    receive do
      {:probe_log, event} ->
        collect_probe_messages([ABSmartly.Test.LogProbe.message(event) | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp exposure_names(event_map), do: Enum.map(event_map["exposures"], & &1["name"])

  describe "publish/1 when the publisher fails" do
    test "returns the publisher error and keeps the pending events" do
      {ctx, _endpoint} = start_context([{:error, "Publish failed"}])

      assert Context.treatment(ctx, "exp_test_ab") == 1
      assert Context.pending(ctx) == 1

      assert {:error, "Publish failed"} = Context.publish(ctx)
      assert Context.pending(ctx) == 1
    end

    test "emits an :error event and no :publish event" do
      {ctx, _endpoint} = start_context([{:error, "Publish failed"}])
      Context.treatment(ctx, "exp_test_ab")
      assert_received {:context_event, :exposure, _}

      assert {:error, "Publish failed"} = Context.publish(ctx)

      assert_received {:context_event, :error, "Publish failed"}
      refute_received {:context_event, :publish, _}
    end

    test "a later publish sends the kept events and then clears them" do
      {ctx, endpoint} = start_context([{:error, "Publish failed"}, :ok])
      Context.treatment(ctx, "exp_test_ab")
      Context.track(ctx, "purchase", %{"amount" => 10})
      assert Context.pending(ctx) == 2

      assert {:error, "Publish failed"} = Context.publish(ctx)
      assert Context.pending(ctx) == 2

      assert :ok = Context.publish(ctx)
      assert Context.pending(ctx) == 0

      assert [failed, published] = ScriptedPublisher.attempts(endpoint)
      assert exposure_names(failed) == ["exp_test_ab"]
      assert exposure_names(published) == ["exp_test_ab"]
      assert Enum.map(published["goals"], & &1["name"]) == ["purchase"]

      assert_received {:context_event, :publish, event_map}
      assert exposure_names(event_map) == ["exp_test_ab"]
    end

    test "a raising publisher is reported as an error and does not crash the context" do
      {ctx, _endpoint} = start_context([{:raise, "connection reset"}])
      Context.treatment(ctx, "exp_test_ab")

      assert {:error, "connection reset"} = Context.publish(ctx)
      assert Process.alive?(ctx)
      assert Context.pending(ctx) == 1
      assert_received {:context_event, :error, "connection reset"}
    end
  end

  describe "publish/1 when the publisher succeeds" do
    test "emits :publish only after the publisher accepts the events" do
      {ctx, endpoint} = start_context([:ok])
      Context.treatment(ctx, "exp_test_ab")

      assert :ok = Context.publish(ctx)
      assert Context.pending(ctx) == 0
      assert [_attempt] = ScriptedPublisher.attempts(endpoint)
      assert_received {:context_event, :publish, _}
      refute_received {:context_event, :error, _}
    end

    test "does not call the publisher when nothing is pending" do
      {ctx, endpoint} = start_context([])

      assert :ok = Context.publish(ctx)
      assert ScriptedPublisher.attempts(endpoint) == []
      refute_received {:context_event, :publish, _}
    end
  end

  describe "finalize/1 when the publisher fails" do
    test "returns the error, keeps the events and leaves the context open" do
      {ctx, _endpoint} = start_context([{:error, "Publish failed"}])
      Context.treatment(ctx, "exp_test_ab")

      assert {:error, "Publish failed"} = Context.finalize(ctx)
      assert Context.is_finalized?(ctx) == false
      assert Context.is_finalizing?(ctx) == false
      assert Context.pending(ctx) == 1
      assert_received {:context_event, :error, "Publish failed"}
      refute_received {:context_event, :finalize, _}
    end

    test "a later finalize publishes the kept events and seals the context" do
      {ctx, endpoint} = start_context([{:error, "Publish failed"}, :ok])
      Context.treatment(ctx, "exp_test_ab")

      assert {:error, "Publish failed"} = Context.finalize(ctx)
      assert :ok = Context.finalize(ctx)

      assert Context.is_finalized?(ctx) == true
      assert Context.pending(ctx) == 0
      assert [_failed, published] = ScriptedPublisher.attempts(endpoint)
      assert exposure_names(published) == ["exp_test_ab"]
      assert_received {:context_event, :finalize, nil}
    end
  end

  describe "failed context load" do
    test "the ready event is emitted before wait_until_ready/2 returns" do
      test_pid = self()

      {:ok, ctx} =
        Context.start_link_async(
          sdk_config("unused"),
          %{
            context_config()
            | event_handler: fn type, _ ->
                Process.sleep(50)
                send(test_pid, {:late, type})
              end
          },
          data_fetcher: fn ->
            Process.sleep(20)
            {:ok, @context_data}
          end
        )

      assert :ok = Context.wait_until_ready(ctx, 1_000)
      assert_received {:late, :ready}
    end

    test "the error event is emitted before wait_until_ready/2 returns" do
      test_pid = self()

      {:ok, ctx} =
        Context.start_link_async(
          sdk_config("unused"),
          %{
            context_config()
            | event_handler: fn type, _ ->
                Process.sleep(50)
                send(test_pid, {:late, type})
              end
          },
          data_fetcher: fn ->
            Process.sleep(20)
            {:error, "boom"}
          end
        )

      assert {:error, "boom"} = Context.wait_until_ready(ctx, 1_000)
      assert_received {:late, :error}
    end

    test "a failing data_fetcher emits one :error event with the reason" do
      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), context_config(),
          data_fetcher: fn -> {:error, "Context load failed"} end
        )

      assert {:error, "Context load failed"} = Context.wait_until_ready(ctx, 1_000)
      assert Context.is_failed?(ctx) == true
      assert Context.is_ready?(ctx) == true
      assert Context.ready_error(ctx) == "Context load failed"

      assert_received {:context_event, :error, "Context load failed"}
      refute_received {:context_event, :error, _}
      refute_received {:context_event, :ready, _}
    end

    test "set_failed/2 emits an :error event with the reason" do
      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), context_config(),
          data_fetcher: fn ->
            Process.sleep(1_000)
            {:error, "late fetch result"}
          end
        )

      assert :ok = Context.set_failed(ctx, :fetch_error)
      assert Context.is_failed?(ctx) == true
      assert Context.ready_error(ctx) == :fetch_error
      assert_received {:context_event, :error, :fetch_error}
    end

    test "SDK.create_context_async/3 starts a supervised context that reaches a terminal state" do
      {:ok, sdk} =
        ABSmartly.SDK.new(
          endpoint: "http://127.0.0.1:1",
          api_key: "k",
          application: "app",
          environment: "test",
          retries: 0,
          timeout: 500
        )

      assert {:ok, ctx} = ABSmartly.SDK.create_context_async(sdk, %{"user_id" => "u1"})
      assert is_pid(ctx)
      assert {:error, _reason} = Context.wait_until_ready(ctx, 5_000)
      assert Context.is_failed?(ctx) == true
    end

    test "SDK timeout bounds each HTTP request" do
      {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(l)

      spawn_link(fn ->
        {:ok, c} = :gen_tcp.accept(l)
        Process.sleep(2_000)
        :gen_tcp.close(c)
      end)

      t0 = System.monotonic_time(:millisecond)

      assert {:error, _} =
               ABSmartly.HTTP.Client.fetch_context(
                 "http://127.0.0.1:#{port}",
                 "k",
                 "a",
                 "e",
                 0,
                 100
               )

      assert System.monotonic_time(:millisecond) - t0 < 1_000
    end

    test "dispose/1 finalizes and releases the supervised context process" do
      {:ok, sdk} =
        ABSmartly.SDK.new(
          endpoint: "http://127.0.0.1:1",
          api_key: "k",
          application: "app",
          environment: "test",
          retries: 0,
          timeout: 200
        )

      {:ok, ctx} = ABSmartly.SDK.create_context_async(sdk, %{"user_id" => "u1"})
      ref = Process.monitor(ctx)
      before = DynamicSupervisor.count_children(ABSmartly.ContextSupervisor).active
      assert :ok = Context.dispose(ctx)
      assert_receive {:DOWN, ^ref, :process, ^ctx, _}, 1_000
      refute Process.alive?(ctx)
      assert DynamicSupervisor.count_children(ABSmartly.ContextSupervisor).active < before
    end

    test "dispose/1 releases the process even when the final publish keeps failing" do
      defmodule FailingPublisher do
        def publish(_e, _k, _a, _env, _events, _retries), do: {:error, "collector down"}
      end

      {:ok, sdk} =
        ABSmartly.SDK.new(
          endpoint: "http://127.0.0.1:1",
          api_key: "k",
          application: "app",
          environment: "test",
          retries: 0,
          timeout: 200
        )

      sdk = %{sdk | config: Map.put(sdk.config, :publisher, FailingPublisher)}
      {:ok, ctx} = ABSmartly.SDK.create_context_async(sdk, %{"user_id" => "u1"})
      :ok = Context.set_data(ctx, %{"experiments" => []})
      :ok = Context.track(ctx, "goal", %{})
      ref = Process.monitor(ctx)

      assert {:error, {:disposed_unpublished, "collector down"}} =
               Context.dispose(ctx, attempts: 2, backoff: 1)

      assert_receive {:DOWN, ^ref, :process, ^ctx, _}, 1_000
    end

    test "dispose/1 is not held up by a blocking publisher at termination" do
      defmodule BlockingPublisher do
        def publish(_e, _k, _a, _env, _events, _retries), do: {:error, "first"}
      end

      {:ok, sdk} =
        ABSmartly.SDK.new(
          endpoint: "http://127.0.0.1:1",
          api_key: "k",
          application: "app",
          environment: "test",
          retries: 0,
          timeout: 50
        )

      sdk = %{sdk | config: Map.put(sdk.config, :publisher, BlockingPublisher)}
      {:ok, ctx} = ABSmartly.SDK.create_context_async(sdk, %{"user_id" => "u1"})
      :ok = Context.set_data(ctx, %{"experiments" => []})
      :ok = Context.track(ctx, "goal", %{})
      t0 = System.monotonic_time(:millisecond)
      assert {:error, {:disposed_unpublished, "first"}} = Context.dispose(ctx, attempts: 1)
      assert System.monotonic_time(:millisecond) - t0 < 2_000
      refute Process.alive?(ctx)
    end

    # As in the JavaScript and Java SDKs, a refresh whose fetch fails logs an
    # :error event (once), returns the error and keeps the current data.
    test "a failed refresh fetch emits an :error event and keeps the data" do
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      fetcher = fn ->
        case Agent.get_and_update(calls, &{&1, &1 + 1}) do
          0 -> {:ok, @context_data}
          # A fetch error whose reason could carry response data.
          _ -> {:error, "HTTP 503 secret-fetch-marker"}
        end
      end

      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), context_config(), data_fetcher: fetcher)

      assert :ok = Context.wait_until_ready(ctx, 1_000)
      assert_received {:context_event, :ready, _}
      experiments = Context.data(ctx).experiments

      ABSmartly.Test.LogProbe.with_probe(ctx, fn ->
        assert {:error, "HTTP 503 secret-fetch-marker"} = Context.refresh(ctx)
        assert_receive {:probe_log, %{level: :error} = event}
        message = ABSmartly.Test.LogProbe.message(event)
        assert message =~ "Failed to refresh context"
        refute message =~ "secret-fetch-marker"
        refute_receive {:probe_log, _}, 20
      end)

      assert_received {:context_event, :error, "HTTP 503 secret-fetch-marker"}
      refute_received {:context_event, :error, _}
      refute_received {:context_event, :refresh, _}
      assert Context.data(ctx).experiments == experiments
      refute Context.is_failed?(ctx)
    end

    test "a refresh that fetches malformed data emits an :error event and keeps the data" do
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      fetcher = fn ->
        case Agent.get_and_update(calls, &{&1, &1 + 1}) do
          0 -> {:ok, @context_data}
          # A JSON array, whose rejection message echoes the payload.
          _ -> {:ok, [%{"config" => "secret-config-marker"}]}
        end
      end

      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), context_config(), data_fetcher: fetcher)

      assert :ok = Context.wait_until_ready(ctx, 1_000)
      assert_received {:context_event, :ready, _}
      experiments = Context.data(ctx).experiments

      # The log names the failure but never copies the rejected response,
      # which can carry configuration; the event reason still has it.
      reason =
        ABSmartly.Test.LogProbe.with_probe(ctx, fn ->
          assert {:error, "Invalid context data" <> _ = reason} = Context.refresh(ctx)
          assert reason =~ "secret-config-marker"
          assert_receive {:probe_log, %{level: :error} = event}
          message = ABSmartly.Test.LogProbe.message(event)
          assert message =~ "Failed to refresh context"
          refute message =~ "secret-config-marker"
          refute_receive {:probe_log, _}, 20
          reason
        end)

      assert_received {:context_event, :error, ^reason}
      refute_received {:context_event, :error, _}
      assert Context.data(ctx).experiments == experiments

      # Data passed to refresh/2 only returns the error, as before.
      assert {:error, _} = Context.refresh(ctx, %{"experiments" => %{"x" => 1}})
      refute_received {:context_event, :error, _}
    end

    # The event reason can hold a rejected response; a handler that crashes
    # on the :error event (one with only :ready and :refresh clauses, one
    # raising with the reason in its message, one that throws and one that
    # exits) must not get it into any log.
    test "a crashing :error handler does not log the rejected response" do
      handlers = [
        fn
          :ready, _ -> :ok
          :refresh, _ -> :ok
        end,
        fn
          :error, reason -> raise ArgumentError, "bad reason #{reason}"
          _, _ -> :ok
        end,
        fn
          :error, reason -> throw({:handler, reason})
          _, _ -> :ok
        end,
        fn
          :error, reason -> exit({:handler, reason})
          _, _ -> :ok
        end
      ]

      for handler <- handlers do
        {:ok, calls} = Agent.start_link(fn -> 0 end)

        fetcher = fn ->
          case Agent.get_and_update(calls, &{&1, &1 + 1}) do
            0 -> {:ok, @context_data}
            _ -> {:ok, [%{"config" => "secret-config-marker"}]}
          end
        end

        {:ok, ctx} =
          Context.start_link_async(
            sdk_config("unused"),
            %{context_config() | event_handler: handler},
            data_fetcher: fetcher
          )

        assert :ok = Context.wait_until_ready(ctx, 1_000)

        messages =
          ABSmartly.Test.LogProbe.with_probe(ctx, fn ->
            assert {:error, reason} = Context.refresh(ctx)
            assert reason =~ "secret-config-marker"
            collect_probe_messages([])
          end)

        assert Enum.any?(messages, &(&1 =~ "Event handler")), inspect(messages)
        refute Enum.any?(messages, &(&1 =~ "secret-config-marker")), inspect(messages)
        assert Process.alive?(ctx)
      end
    end

    # The same for any event: a handler with only a :ready clause crashes on
    # the goal event, whose data (the goal name and properties) must not
    # reach the log either.
    test "a handler crashing on a non-error event does not log its data" do
      handlers = [
        fn :ready, _ -> :ok end,
        fn
          :goal, goal -> raise ArgumentError, "bad goal #{goal.name}"
          _, _ -> :ok
        end,
        fn
          :goal, goal -> throw({:handler, goal.name})
          _, _ -> :ok
        end,
        fn
          :goal, goal -> exit({:handler, goal.name})
          _, _ -> :ok
        end
      ]

      for handler <- handlers do
        {:ok, ctx} =
          Context.start_link_async(
            sdk_config("unused"),
            %{context_config() | event_handler: handler},
            data_fetcher: fn -> {:ok, @context_data} end
          )

        assert :ok = Context.wait_until_ready(ctx, 1_000)

        messages =
          ABSmartly.Test.LogProbe.with_probe(ctx, fn ->
            :ok = Context.track(ctx, "secret-goal-marker", %{"secret-prop-marker" => 1})
            collect_probe_messages([])
          end)

        assert Enum.any?(messages, &(&1 =~ "Event handler")), inspect(messages)
        refute Enum.any?(messages, &(&1 =~ "secret-")), inspect(messages)
        assert Process.alive?(ctx)
      end
    end

    # Installing a fetched response can fail after the SDK has parsed parts of
    # it (here a switchback without unitType whose first variant config is
    # malformed JSON and whose second variant is not a map). No parser or
    # refresh log may print the rejected values or a decode error that
    # carries them; the caller and :error callback still get the reason.
    test "a rejected fetched switchback does not log its variant configuration" do
      switchback = %{
        "id" => 9,
        "name" => "sb_rejected",
        "iteration" => 1,
        "seedHi" => 1,
        "seedLo" => 2,
        "split" => [0.5, 0.5],
        "trafficSeedHi" => 3,
        "trafficSeedLo" => 4,
        "trafficSplit" => [0.0, 1.0],
        "fullOnVariant" => 0,
        "applications" => [%{"name" => "website"}],
        "randomizationType" => "switchback",
        "switchbackClusters" => %Jason.OrderedObject{values: [{"user_id", "city"}]},
        "switchbackStartAt" => 0,
        "switchbackPeriodMs" => 3_600_000,
        "variants" => [%{"name" => "A", "config" => ~s({"secret-variant-marker": )}, 7]
      }

      {:ok, calls} = Agent.start_link(fn -> 0 end)

      fetcher = fn ->
        case Agent.get_and_update(calls, &{&1, &1 + 1}) do
          0 -> {:ok, @context_data}
          _ -> {:ok, %{"experiments" => [switchback]}}
        end
      end

      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), context_config(), data_fetcher: fetcher)

      assert :ok = Context.wait_until_ready(ctx, 1_000)
      experiments = Context.data(ctx).experiments

      messages =
        ABSmartly.Test.LogProbe.with_probe(ctx, fn ->
          assert {:error, "Invalid context data" <> _} = Context.refresh(ctx)
          collect_probe_messages([])
        end)

      # The parser was reached (it logged the experiment and byte offset)
      # before the install failed, and neither log carries the config.
      assert Enum.any?(
               messages,
               &(&1 =~
                   ~r/Failed to parse variant config JSON of experiment "sb_rejected" at byte \d+/)
             ),
             inspect(messages)

      assert Enum.any?(messages, &(&1 =~ "Failed to refresh context")), inspect(messages)
      refute Enum.any?(messages, &(&1 =~ "secret-variant-marker")), inspect(messages)
      assert_received {:context_event, :error, "Invalid context data" <> _}
      assert Context.data(ctx).experiments == experiments
    end

    test "malformed refresh data returns an error and keeps the context alive" do
      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), context_config(),
          data_fetcher: fn -> {:ok, %{"experiments" => []}} end
        )

      assert :ok = Context.wait_until_ready(ctx, 1_000)
      assert {:error, _} = Context.refresh(ctx, %{"experiments" => %{"x" => 1}})
      assert Process.alive?(ctx)

      bad = %{
        "experiments" => [
          %{
            "id" => 1,
            "name" => "e",
            "unitType" => "user",
            "split" => [0.5, 0.5],
            "variants" => 42
          }
        ]
      }

      assert {:error, _} = Context.refresh(ctx, bad)
      assert Process.alive?(ctx)
      assert :ok = Context.refresh(ctx, %{"experiments" => []})
    end

    test "split with a non-list value is rejected without killing the context" do
      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), context_config(),
          data_fetcher: fn -> {:ok, %{"experiments" => []}} end
        )

      assert :ok = Context.wait_until_ready(ctx, 1_000)
      bad = %{"experiments" => [%{"id" => 1, "name" => "e", "unitType" => "user", "split" => 42}]}
      assert {:error, _} = Context.refresh(ctx, bad)
      assert Process.alive?(ctx)
    end

    # D7 / JS context.ts:363-376,579-631 - a plain cached assignment is not
    # evicted by adding its unit.
    test "adding a missing unit keeps a cached assignment" do
      exp = fn aud ->
        %{
          "id" => 1,
          "name" => "e",
          "unitType" => "user",
          "iteration" => 1,
          "seedHi" => 1,
          "seedLo" => 2,
          "split" => [0, 1],
          "trafficSeedHi" => 3,
          "trafficSeedLo" => 4,
          "trafficSplit" => [0, 1],
          "variants" => [%{"config" => nil}, %{"config" => nil}],
          "audienceStrict" => true,
          "audience" => Jason.encode!(%{"filter" => [%{"value" => aud}]})
        }
      end

      cfg = %{context_config() | units: %{}}

      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), cfg,
          data_fetcher: fn -> {:ok, %{"experiments" => [exp.(true)]}} end
        )

      assert :ok = Context.wait_until_ready(ctx, 1_000)
      assert Context.peek(ctx, "e") == 0
      assert :ok = Context.set_unit(ctx, "user", "u")
      assert Context.peek(ctx, "e") == 0
    end

    test "an audience-only refresh keeps a cached assignment the new audience would reject" do
      exp = fn aud ->
        %{
          "id" => 1,
          "name" => "e",
          "unitType" => "session_id",
          "iteration" => 1,
          "seedHi" => 1,
          "seedLo" => 2,
          "split" => [0, 1],
          "trafficSeedHi" => 3,
          "trafficSeedLo" => 4,
          "trafficSplit" => [0, 1],
          "variants" => [%{"config" => nil}, %{"config" => nil}],
          "audienceStrict" => true,
          "audience" => Jason.encode!(%{"filter" => [%{"value" => aud}]})
        }
      end

      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), context_config(),
          data_fetcher: fn -> {:ok, %{"experiments" => [exp.(true)]}} end
        )

      assert :ok = Context.wait_until_ready(ctx, 1_000)
      assert Context.peek(ctx, "e") == 1
      assert :ok = Context.refresh(ctx, %{"experiments" => [exp.(false)]})
      assert Context.peek(ctx, "e") == 1
    end

    test "malformed customFieldValues is rejected without killing the context" do
      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), context_config(),
          data_fetcher: fn -> {:ok, %{"experiments" => []}} end
        )

      assert :ok = Context.wait_until_ready(ctx, 1_000)

      bad = %{
        "experiments" => [
          %{
            "id" => 1,
            "name" => "e",
            "unitType" => "user",
            "split" => [0, 1],
            "customFieldValues" => 42
          }
        ]
      }

      assert {:error, _} = Context.refresh(ctx, bad)
      assert Process.alive?(ctx)
      assert Context.custom_field_keys(ctx) == []
    end

    # D7 / JS context.ts:363-376,579-631: adding a unit does not evict a plain
    # assignment and audience is only re-evaluated on attribute change, so
    # neither a later unit nor an audience-only refresh recalculates it.
    test "treatments stay sticky after unit add / audience-only refresh" do
      defmodule CapturePublisher do
        def publish(_e, _k, _a, _env, events, _r) do
          send(:capture_pub, {:published, events})
          :ok
        end
      end

      exp = fn aud ->
        %{
          "id" => 1,
          "name" => "e",
          "unitType" => "user",
          "iteration" => 1,
          "seedHi" => 1,
          "seedLo" => 2,
          "split" => [0, 1],
          "trafficSeedHi" => 3,
          "trafficSeedLo" => 4,
          "trafficSplit" => [0, 1],
          "variants" => [%{"config" => nil}, %{"config" => nil}],
          "audienceStrict" => true,
          "audience" => Jason.encode!(%{"filter" => [%{"value" => aud}]})
        }
      end

      Process.register(self(), :capture_pub)
      cfg = %{context_config() | units: %{}}
      sdk = %{sdk_config("unused") | publisher: CapturePublisher}

      {:ok, ctx} =
        Context.start_link_async(sdk, cfg,
          data_fetcher: fn -> {:ok, %{"experiments" => [exp.(true)]}} end
        )

      assert :ok = Context.wait_until_ready(ctx, 1_000)
      assert Context.treatment(ctx, "e") == 0
      :ok = Context.set_unit(ctx, "user", "u")
      assert Context.treatment(ctx, "e") == 0
      :ok = Context.publish(ctx)
      assert_receive {:published, ev1}, 1_000
      assert [%{"name" => "e", "variant" => 0}] = ev1["exposures"]

      :ok = Context.refresh(ctx, %{"experiments" => [exp.(false)]})
      assert Context.treatment(ctx, "e") == 0
      assert Context.pending(ctx) == 0
    end

    test "json custom field with non-string value does not kill the context" do
      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), context_config(),
          data_fetcher: fn -> {:ok, %{"experiments" => []}} end
        )

      assert :ok = Context.wait_until_ready(ctx, 1_000)

      data = %{
        "experiments" => [
          %{
            "id" => 1,
            "name" => "e",
            "unitType" => "user",
            "split" => [0, 1],
            "customFieldValues" => [%{"name" => "meta", "type" => "json", "value" => 42}]
          }
        ]
      }

      assert :ok = Context.refresh(ctx, data)
      assert Context.custom_field_value(ctx, "e", "meta") == nil
      assert Process.alive?(ctx)
    end

    # D4 / JS context.ts:1323-1346 - refresh on a failed context is a no-op success
    test "refresh on a failed context is a successful no-op" do
      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), context_config(),
          data_fetcher: fn -> {:error, "down"} end
        )

      assert {:error, "down"} = Context.wait_until_ready(ctx, 1_000)

      data = %{
        "experiments" => [
          %{
            "id" => 1,
            "name" => "e",
            "unitType" => "session_id",
            "iteration" => 1,
            "seedHi" => 1,
            "seedLo" => 2,
            "split" => [0, 1],
            "trafficSeedHi" => 3,
            "trafficSeedLo" => 4,
            "trafficSplit" => [0, 1],
            "variants" => [%{"config" => nil}, %{"config" => nil}]
          }
        ]
      }

      assert :ok = Context.refresh(ctx, data)
      assert Context.is_failed?(ctx)
      assert Context.treatment(ctx, "e") == 0
    end

    test "unchanged set_unit keeps exposure dedup; supervisor shutdown publishes pending events" do
      defmodule ShutdownPublisher do
        def publish(_e, _k, _a, _env, events, _r) do
          send(:shutdown_pub, {:published, events})
          :ok
        end
      end

      Process.register(self(), :shutdown_pub)
      sdk = %{sdk_config("unused") | publisher: ShutdownPublisher}

      data = %{
        "experiments" => [
          %{
            "id" => 1,
            "name" => "e",
            "unitType" => "session_id",
            "iteration" => 1,
            "seedHi" => 1,
            "seedLo" => 2,
            "split" => [0, 1],
            "trafficSeedHi" => 3,
            "trafficSeedLo" => 4,
            "trafficSplit" => [0, 1],
            "variants" => [%{"config" => nil}, %{"config" => nil}]
          }
        ]
      }

      spec = %{
        id: Context,
        start:
          {Context, :start_link_async,
           [sdk, context_config(), [data_fetcher: fn -> {:ok, data} end]]},
        restart: :temporary,
        shutdown: 5_000
      }

      {:ok, ctx} = DynamicSupervisor.start_child(ABSmartly.ContextSupervisor, spec)
      assert :ok = Context.wait_until_ready(ctx, 1_000)
      assert Context.treatment(ctx, "e") == 1
      :ok = Context.set_unit(ctx, "session_id", "e791e240fcd3df7d238cfc285f475e8152fcc0ec")
      assert Context.treatment(ctx, "e") == 1
      :ok = Context.track(ctx, "g", %{})
      :ok = DynamicSupervisor.terminate_child(ABSmartly.ContextSupervisor, ctx)
      assert_receive {:published, ev}, 2_000
      assert length(ev["exposures"]) == 1
      assert length(ev["goals"]) == 1
    end

    # D1 / JS context.ts:318-319,533-536 - refresh before ready is rejected;
    # readiness waiters are still released when the load completes.
    test "refresh on a loading context is rejected and waiters still resolve" do
      {:ok, ctx} =
        Context.start_link_async(sdk_config("unused"), context_config(),
          data_fetcher: fn ->
            Process.sleep(300)
            {:ok, %{"experiments" => []}}
          end
        )

      waiter = Task.async(fn -> Context.wait_until_ready(ctx, 2_000) end)
      Process.sleep(50)

      assert {:error, "ABsmartly Context is not yet ready."} =
               Context.refresh(ctx, %{"experiments" => []})

      assert :ok = Task.await(waiter, 3_000)
    end

    test "child_spec shutdown budget covers the publisher-aware termination deadline" do
      cfg = %{sdk_config("unused") | timeout: 50, retries: 0}
      assert Context.child_spec([cfg, %Types.ContextData{}, context_config()]).shutdown >= 7_000

      assert Context.shutdown_timeout(%{cfg | publisher: ABSmartly.DefaultContextPublisher}) >=
               2_000
    end

    # A custom publisher that implements publish/8 is called through
    # Context.publish/1 with the SDK timeout and the configured application
    # version (before publish/7 and publish/6).
    test "a custom publish/8 publisher receives the timeout and application version" do
      defmodule VersionPublisher do
        def publish(endpoint, _k, _a, _env, event_map, retries, timeout, version) do
          send(
            String.to_existing_atom(endpoint),
            {:publish8, event_map, retries, timeout, version}
          )

          :ok
        end

        def publish(_e, _k, _a, _env, _events, _r, _t), do: raise("publish/7 called")
        def publish(_e, _k, _a, _env, _events, _r), do: raise("publish/6 called")
      end

      name = :"version_publisher_#{System.unique_integer([:positive])}"
      Process.register(self(), name)

      cfg = %{
        sdk_config(Atom.to_string(name))
        | publisher: VersionPublisher,
          timeout: 100,
          retries: 2,
          application_version: 42
      }

      data = Types.ContextData.from_map(@context_data)
      {:ok, ctx} = Context.start_link(cfg, data, context_config())
      :ok = Context.track(ctx, "goal", %{})
      assert :ok = Context.publish(ctx)
      assert_receive {:publish8, %{"goals" => [%{"name" => "goal"}]}, 2, 100, 42}
    end

    # A publisher with publish/7 or publish/8 gets the SDK timeout, so its
    # deadline is the HTTP-derived one; a publish/6-only publisher keeps the
    # historical 5 s floor.
    test "publish/7 and publish/8 publishers use the derived deadline, publish/6 the 5 s floor" do
      defmodule Publisher6 do
        def publish(_e, _k, _a, _env, _events, _r), do: :ok
      end

      defmodule Publisher7 do
        def publish(_e, _k, _a, _env, _events, _r, _t), do: :ok
      end

      defmodule Publisher8 do
        def publish(_e, _k, _a, _env, _events, _r, _t, _v), do: :ok
      end

      cfg = %{sdk_config("unused") | timeout: 50, retries: 0}
      budget = &Context.shutdown_timeout(%{cfg | publisher: &1})

      assert budget.(Publisher7) == budget.(Publisher8)
      assert budget.(Publisher6) == 5_000 + 2_000
      assert budget.(Publisher8) < budget.(Publisher6)
    end

    @tag timeout: 20_000
    test "supervisor shutdown cancels a blocking trap_exit publisher within the child budget" do
      defmodule StuckPublisher do
        def publish(_e, _k, _a, _env, _events, _r) do
          Process.flag(:trap_exit, true)
          send(:stuck_pub, {:publisher_pid, self()})
          Process.sleep(:infinity)
        end
      end

      Process.register(self(), :stuck_pub)
      sdk = %{sdk_config("unused") | publisher: StuckPublisher, timeout: 50, retries: 0}
      spec = Context.child_spec([sdk, %Types.ContextData{}, context_config()])

      {:ok, ctx} = DynamicSupervisor.start_child(ABSmartly.ContextSupervisor, spec)
      :ok = Context.track(ctx, "g", %{})
      ref = Process.monitor(ctx)
      :ok = DynamicSupervisor.terminate_child(ABSmartly.ContextSupervisor, ctx)
      assert_receive {:DOWN, ^ref, :process, ^ctx, reason}, 10_000
      assert reason == :shutdown
      assert_received {:publisher_pid, pub}
      refute Process.alive?(pub)
    end

    @tag timeout: 60_000
    test "queue overflow evicts the oldest pending exposures and goals" do
      defmodule OverflowPublisher do
        def publish(_e, _k, _a, _env, events, _r) do
          send(:overflow_pub, {:published, events})
          :ok
        end
      end

      Process.register(self(), :overflow_pub)
      sdk = %{sdk_config("unused") | publisher: OverflowPublisher}

      {:ok, ctx} =
        Context.start_link_async(sdk, context_config(),
          data_fetcher: fn -> {:ok, %{"experiments" => []}} end
        )

      assert :ok = Context.wait_until_ready(ctx, 1_000)

      for i <- 1..10_002 do
        Context.set_override(ctx, "exp_#{i}", 1)
        Context.treatment(ctx, "exp_#{i}")
        Context.track(ctx, "goal_#{i}", nil)
      end

      assert Context.pending(ctx) == 20_000
      :ok = Context.publish(ctx)
      assert_receive {:published, ev}, 30_000

      exp_names = MapSet.new(ev["exposures"], & &1["name"])
      goal_names = MapSet.new(ev["goals"], & &1["name"])
      assert MapSet.size(exp_names) == 10_000
      assert MapSet.size(goal_names) == 10_000

      for i <- [1, 2] do
        refute MapSet.member?(exp_names, "exp_#{i}")
        refute MapSet.member?(goal_names, "goal_#{i}")
      end

      for i <- [3, 10_001, 10_002] do
        assert MapSet.member?(exp_names, "exp_#{i}")
        assert MapSet.member?(goal_names, "goal_#{i}")
      end
    end

    @tag timeout: 30_000
    test "supervisor shutdown during an in-flight publish stays within the child budget" do
      defmodule InflightPublisher do
        def publish(_e, _k, _a, _env, _events, _r) do
          Process.flag(:trap_exit, true)
          send(:inflight_pub, {:publisher_pid, self()})
          Process.sleep(:infinity)
        end
      end

      Process.register(self(), :inflight_pub)
      sdk = %{sdk_config("unused") | publisher: InflightPublisher, timeout: 500, retries: 10}
      spec = Context.child_spec([sdk, %Types.ContextData{}, context_config()])
      {:ok, ctx} = DynamicSupervisor.start_child(ABSmartly.ContextSupervisor, spec)
      :ok = Context.track(ctx, "g", %{})
      ref = Process.monitor(ctx)
      spawn(fn -> Context.publish(ctx) end)
      assert_receive {:publisher_pid, pub1}, 2_000

      t0 = System.monotonic_time(:millisecond)
      :ok = DynamicSupervisor.terminate_child(ABSmartly.ContextSupervisor, ctx)
      assert_receive {:DOWN, ^ref, :process, ^ctx, reason}, 20_000
      assert reason == :shutdown
      assert System.monotonic_time(:millisecond) - t0 < spec.shutdown
      refute Process.alive?(pub1)
      # the termination publish's task must not be orphaned either
      receive do
        {:publisher_pid, pub2} -> refute Process.alive?(pub2)
      after
        0 -> :ok
      end
    end

    defp exp_map(name, unit, extra \\ %{}) do
      Map.merge(
        %{
          "id" => 1,
          "name" => name,
          "unitType" => unit,
          "iteration" => 1,
          "seedHi" => 1,
          "seedLo" => 2,
          "split" => [0, 1],
          "trafficSeedHi" => 3,
          "trafficSeedLo" => 4,
          "trafficSplit" => [0, 1],
          "variants" => [%{"config" => nil}, %{"config" => nil}]
        },
        extra
      )
    end

    defp ready_ctx(experiments, cfg \\ nil, sdk \\ nil) do
      {:ok, ctx} =
        Context.start_link_async(sdk || sdk_config("unused"), cfg || context_config(),
          data_fetcher: fn -> {:ok, %{"experiments" => experiments}} end
        )

      assert :ok = Context.wait_until_ready(ctx, 1_000)
      ctx
    end

    test "custom assignment cannot bypass strict audience exclusion" do
      aud = Jason.encode!(%{"filter" => [%{"value" => false}]})
      e = exp_map("e", "session_id", %{"audienceStrict" => true, "audience" => aud})

      ctx = ready_ctx([e])
      assert Context.peek(ctx, "e") == 0
      :ok = Context.set_custom_assignment(ctx, "e", 1)
      assert Context.peek(ctx, "e") == 0

      ctx2 = ready_ctx([e])
      :ok = Context.set_custom_assignment(ctx2, "e", 1)
      assert Context.peek(ctx2, "e") == 0
    end

    test "variable_value stops exposing candidates after the winner" do
      full = fn id, name, color ->
        exp_map(name, "session_id", %{
          "id" => id,
          "fullOnVariant" => 1,
          "variants" => [%{"config" => nil}, %{"config" => Jason.encode!(%{"color" => color})}]
        })
      end

      defmodule VarPublisher do
        def publish(_e, _k, _a, _env, events, _r) do
          send(:var_pub, {:published, events})
          :ok
        end
      end

      Process.register(self(), :var_pub)

      ctx =
        ready_ctx([full.(1, "e", "red"), full.(2, "f", "blue")], nil, %{
          sdk_config("unused")
          | publisher: VarPublisher
        })

      assert Context.variable_value(ctx, "color", "d") == "red"
      :ok = Context.publish(ctx)
      assert_receive {:published, ev}, 1_000
      assert Enum.map(ev["exposures"], & &1["name"]) == ["e"]
    end

    test "refreshing only the unit type recalculates and re-exposes" do
      defmodule UnitTypePublisher do
        def publish(_e, _k, _a, _env, events, _r) do
          send(:ut_pub, {:published, events})
          :ok
        end
      end

      Process.register(self(), :ut_pub)

      ctx =
        ready_ctx([exp_map("e", "session_id")], nil, %{
          sdk_config("unused")
          | publisher: UnitTypePublisher
        })

      assert Context.treatment(ctx, "e") == 1
      :ok = Context.publish(ctx)
      assert_receive {:published, _}, 1_000

      :ok = Context.refresh(ctx, %{"experiments" => [exp_map("e", "device")]})
      assert Context.treatment(ctx, "e") == 0
      :ok = Context.publish(ctx)
      assert_receive {:published, ev}, 1_000

      assert [%{"name" => "e", "assigned" => false}] =
               Enum.map(ev["exposures"], &Map.take(&1, ["name", "assigned"]))
    end

    @tag timeout: 30_000
    test "supervisor shutdown during an in-flight refresh stays within the child budget" do
      defmodule RefreshPublisher do
        def publish(_e, _k, _a, _env, events, _r) do
          send(:rf_pub, {:published, events})
          :ok
        end
      end

      Process.register(self(), :rf_pub)

      sdk = %{
        sdk_config("unused")
        | publisher: RefreshPublisher,
          endpoint: "http://127.0.0.1:1",
          timeout: 50,
          retries: 10
      }

      spec = Context.child_spec([sdk, %Types.ContextData{}, context_config()])
      {:ok, ctx} = DynamicSupervisor.start_child(ABSmartly.ContextSupervisor, spec)
      :ok = Context.track(ctx, "g", %{})
      ref = Process.monitor(ctx)
      spawn(fn -> catch_exit(Context.refresh(ctx)) end)
      Process.sleep(200)

      t0 = System.monotonic_time(:millisecond)
      :ok = DynamicSupervisor.terminate_child(ABSmartly.ContextSupervisor, ctx)
      assert_receive {:DOWN, ^ref, :process, ^ctx, :shutdown}, 20_000
      assert System.monotonic_time(:millisecond) - t0 < spec.shutdown
      assert_received {:published, ev}
      assert length(ev["goals"]) == 1
    end

    test "a redirected event upload is not acknowledged and keeps events queued" do
      {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(l)
      parent = self()

      acceptor =
        spawn_link(fn ->
          loop = fn loop ->
            case :gen_tcp.accept(l, 10_000) do
              {:ok, c} ->
                {:ok, req} = :gen_tcp.recv(c, 0, 5_000)
                send(parent, {:request, hd(String.split(req, " "))})

                :gen_tcp.send(
                  c,
                  "HTTP/1.1 301 Moved Permanently\r\nlocation: /canonical/context\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
                )

                :gen_tcp.close(c)
                loop.(loop)

              _ ->
                :ok
            end
          end

          loop.(loop)
        end)

      sdk = %{
        sdk_config("unused")
        | endpoint: "http://127.0.0.1:#{port}",
          retries: 0,
          timeout: 2_000,
          publisher: ABSmartly.DefaultContextPublisher
      }

      {:ok, ctx} =
        Context.start_link_async(sdk, context_config(),
          data_fetcher: fn -> {:ok, %{"experiments" => []}} end
        )

      assert :ok = Context.wait_until_ready(ctx, 1_000)
      :ok = Context.track(ctx, "g", %{})
      assert {:error, _} = Context.publish(ctx)
      assert Context.pending(ctx) == 1
      assert_receive {:request, "PUT"}, 5_000
      refute_receive {:request, "GET"}, 300
      Process.unlink(acceptor)
      Process.exit(acceptor, :kill)
    end

    @tag timeout: 30_000
    test "SDK requests bypass an exhausted default hackney pool" do
      {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(l)

      acceptor =
        spawn_link(fn ->
          loop = fn loop ->
            case :gen_tcp.accept(l, 20_000) do
              {:ok, c} ->
                spawn(fn ->
                  _ = :gen_tcp.recv(c, 0, 5_000)
                  body = ~s({"experiments":[]})

                  :gen_tcp.send(
                    c,
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n#{body}"
                  )

                  :gen_tcp.close(c)
                end)

                loop.(loop)

              _ ->
                :ok
            end
          end

          loop.(loop)
        end)

      # Occupy every default-pool per-host slot with a request that never completes.

      {:ok, hog_listen} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, hog_port} = :inet.port(hog_listen)

      hogs =
        for _ <- 1..60 do
          spawn(fn ->
            HTTPoison.get("http://127.0.0.1:#{hog_port}/x", [], recv_timeout: 20_000)
          end)
        end

      Process.sleep(500)

      # SDK fetch to the responsive server on the same host must still work.
      assert {:ok, %{"experiments" => []}} =
               ABSmartly.HTTP.Client.fetch_context(
                 "http://127.0.0.1:#{port}",
                 "k",
                 "a",
                 "e",
                 0,
                 1_000
               )

      Enum.each(hogs, &Process.exit(&1, :kill))
      Process.unlink(acceptor)
      Process.exit(acceptor, :kill)
    end
  end
end
