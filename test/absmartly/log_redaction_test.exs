defmodule ABSmartly.LogRedactionTest do
  @moduledoc """
  The SDK never copies collector payload values, or decode errors that carry
  them, into its logs: each parser and publish diagnostic names what failed,
  not the value. Every case logs and is asserted marker-free.
  """

  use ExUnit.Case, async: true

  alias ABSmartly.{Context, Matcher, Types}
  alias ABSmartly.Test.LogProbe

  @marker "secret-payload-marker"

  defp experiment(overrides) do
    Map.merge(
      %{
        "id" => 1,
        "name" => "exp",
        "unitType" => "session_id",
        "iteration" => 1,
        "seedHi" => 1,
        "seedLo" => 2,
        "split" => [0.5, 0.5],
        "trafficSeedHi" => 3,
        "trafficSeedLo" => 4,
        "trafficSplit" => [0.0, 1.0],
        "fullOnVariant" => 0,
        "applications" => [%{"name" => "website"}],
        "variants" => [%{"name" => "A", "config" => nil}, %{"name" => "B", "config" => nil}]
      },
      overrides
    )
  end

  defmodule FailingPublisher do
    def publish(_e, _k, _a, _env, _events, _r),
      do: {:error, "collector said secret-payload-marker"}
  end

  defp start(experiments, publisher \\ ABSmartly.Test.OkPublisher) do
    config = %Types.SDKConfig{
      endpoint: "http://unused",
      api_key: "k",
      application: "website",
      environment: "production",
      publisher: publisher
    }

    {:ok, data} = Context.safe_context_data(%{"experiments" => experiments})

    {:ok, ctx} =
      Context.start_link(config, data, %Types.ContextConfig{units: %{"session_id" => "u1"}})

    ctx
  end

  # Runs `fun` with the probe on the caller and `ctx`; returns the messages.
  defp logged(pids, fun) do
    LogProbe.with_probe(pids, fn ->
      fun.()
      collect([])
    end)
  end

  defp collect(acc) do
    receive do
      {:probe_log, event} -> collect([LogProbe.message(event) | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end

  defp assert_redacted(messages, expected) do
    assert Enum.any?(messages, &(&1 =~ expected)), inspect(messages)
    refute Enum.any?(messages, &(&1 =~ @marker)), inspect(messages)
  end

  test "malformed and non-object variant configs" do
    for {config, expected} <- [
          {~s({"#{@marker}": ), "Failed to parse variant config JSON"},
          {~s(["#{@marker}"]), "not an object"}
        ] do
      variants = [%{"name" => "A", "config" => config}, %{"name" => "B", "config" => config}]

      messages =
        logged([self()], fn ->
          ctx = start([experiment(%{"variants" => variants})])
          send(self(), {:ctx, ctx})
        end)

      receive do
        {:ctx, ctx} ->
          more = logged([ctx], fn -> Context.variable_value(ctx, "x", :default) end)
          assert_redacted(messages ++ more, expected)
      end
    end
  end

  test "a malformed audience" do
    messages =
      logged([self()], fn -> start([experiment(%{"audience" => ~s({"#{@marker}": )})]) end)

    assert_redacted(messages, "Failed to parse audience JSON")
  end

  test "a malformed JSON custom field" do
    field = %{"name" => "f", "type" => "json", "value" => ~s({"#{@marker}": )}
    ctx = start([experiment(%{"customFieldValues" => [field]})])
    messages = logged([ctx], fn -> Context.custom_field_value(ctx, "exp", "f") end)
    assert_redacted(messages, "Failed to parse custom field JSON")
  end

  test "malformed assignmentRules, as a string and as a non-string" do
    messages = logged([self()], fn -> Matcher.parse_rules(~s({"#{@marker}": )) end)
    assert_redacted(messages, "Failed to parse assignmentRules JSON")

    messages =
      logged([self()], fn ->
        Types.ExperimentData.from_map(experiment(%{"assignmentRules" => %{@marker => 1}}))
      end)

    assert_redacted(messages, "Ignoring assignmentRules")
  end

  test "an audience filter that is not a list, map or filter object" do
    messages = logged([self()], fn -> Matcher.evaluate(%{"filter" => @marker}, []) end)
    assert_redacted(messages, "Filter key is not a list or map")

    messages = logged([self()], fn -> Matcher.evaluate([@marker], []) end)
    assert_redacted(messages, "Invalid filter type")
  end

  test "a failed publish" do
    ctx = start([experiment(%{})], FailingPublisher)
    :ok = Context.track(ctx, "goal", %{})

    messages =
      logged([ctx], fn -> assert {:error, _} = Context.publish(ctx) end)

    assert_redacted(messages, "Failed to publish events")
  end
end
