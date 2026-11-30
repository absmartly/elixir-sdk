defmodule ABSmartly.ForwardCompatTest do
  @moduledoc """
  The context payload must stay forward compatible: unknown fields at any
  level (payload, experiment, variant, rule), unknown rule types and operators,
  and malformed optional `assignmentRules` must not fail the context or affect
  other experiments.
  """

  use ExUnit.Case, async: true

  alias ABSmartly.{Context, Types, Utils, VariantAssigner}

  @holdouts_fixture Path.expand("../fixtures/holdouts_forward_compat.json", __DIR__)

  @session "e791e240fcd3df7d238cfc285f475e8152fcc0ec"

  defp experiment(id, name, assignment_rules, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "name" => name,
        "iteration" => 1,
        "unitType" => "session_id",
        "seedHi" => 55_006_150,
        "seedLo" => 47_189_152,
        "split" => [0.34, 0.33, 0.33],
        "trafficSeedHi" => 705_671_872,
        "trafficSeedLo" => 212_903_484,
        "trafficSplit" => [0.0, 1.0],
        "fullOnVariant" => 0,
        "applications" => [%{"name" => "website"}],
        "variants" => [
          %{"name" => "A", "config" => nil, "futureField" => 1},
          %{"name" => "B", "config" => "{\"color\":\"blue\"}", "futureField" => [1]},
          %{"name" => "C", "config" => "{\"color\":\"red\"}", "futureField" => %{"x" => 1}}
        ],
        "audience" => nil,
        "audienceStrict" => false,
        "customFieldValues" => nil,
        "assignmentRules" => assignment_rules
      },
      extra
    )
  end

  defp normal_variant,
    do:
      VariantAssigner.assign(
        Utils.hash_unit(@session),
        [0.34, 0.33, 0.33],
        55_006_150,
        47_189_152
      )

  # Goes through the same decoding as a fetched payload.
  defp start_context(payload, units \\ %{"session_id" => @session}) do
    {:ok, decoded} = payload |> Jason.encode!() |> ABSmartly.Switchback.Json.decode()
    {:ok, data} = Context.safe_context_data(decoded)

    sdk_config = %Types.SDKConfig{
      endpoint: "https://test.absmartly.io/v1",
      api_key: "test-api-key",
      application: "website",
      environment: "production",
      publisher: ABSmartly.Test.OkPublisher
    }

    context_config = %Types.ContextConfig{
      units: units,
      attributes: [],
      overrides: %{},
      custom_assignments: %{}
    }

    {:ok, ctx} = Context.start_link(sdk_config, data, context_config)
    ctx
  end

  test "unknown fields at every level are ignored" do
    rules =
      Jason.encode!(%{
        "futureField" => true,
        "rules" => [
          %{
            "name" => "all",
            "type" => "assign",
            "variant" => 1,
            "futureField" => %{"nested" => [1, 2]},
            "conditions" => %{"value" => true}
          }
        ]
      })

    ctx =
      start_context(%{
        "futureField" => %{"anything" => [1, "two"]},
        "experiments" => [
          experiment(1, "exp_rules", rules, %{"futureField" => "x", "futureList" => [1]})
        ]
      })

    assert Context.is_ready?(ctx)
    assert Context.treatment(ctx, "exp_rules") == 1
    assert Context.variable_value(ctx, "color", "none") == "blue"
  end

  test "unknown rule types and operators are skipped for the next rule" do
    rules =
      Jason.encode!(%{
        "rules" => [
          %{"type" => "futureType", "variant" => 0},
          %{"type" => "assign", "variant" => 0, "conditions" => %{"future_op" => [1, 2]}},
          %{"type" => "assign", "variant" => 1}
        ]
      })

    ctx = start_context(%{"experiments" => [experiment(1, "exp_rules", rules)]})
    assert Context.treatment(ctx, "exp_rules") == 1
  end

  test "malformed optional assignmentRules only affect their own experiment" do
    valid = Jason.encode!(%{"rules" => [%{"type" => "assign", "variant" => 1}]})

    malformed = [
      nil,
      "",
      "not json",
      "null",
      "[]",
      "{\"rules\":null}",
      "{\"rules\":\"x\"}",
      "{\"rules\":[null, 1, \"x\", []]}",
      42,
      %{"rules" => []},
      ["rules"]
    ]

    bad =
      malformed |> Enum.with_index(2) |> Enum.map(fn {r, i} -> experiment(i, "bad_#{i}", r) end)

    ctx =
      start_context(%{
        "experiments" => [experiment(1, "first", valid)] ++ bad ++ [experiment(99, "last", valid)]
      })

    assert Context.treatment(ctx, "first") == 1
    assert Context.treatment(ctx, "last") == 1

    for %{"name" => name, "assignmentRules" => r} <- bad do
      assert Context.treatment(ctx, name) == normal_variant(), inspect(r)
    end
  end

  test "unknown and malformed fields in holdouts are ignored, with no log output" do
    payload = @holdouts_fixture |> File.read!() |> Jason.decode!()

    # Decoding runs in this process and evaluation in the context's, so only
    # their log events count: other tests run concurrently (async: true).
    {log, ctx} =
      log_events_of_self_and_context(fn ->
        start_context(payload, %{"session_id" => @session, "user_id" => @session})
      end)

    assert Context.is_ready?(ctx)

    assert Context.treatment(ctx, "exp_covered_a") == 0
    assert Context.variable_value(ctx, "color", "none") == "none"
    assert Context.treatment(ctx, "exp_covered_b") == 1
    assert Context.treatment(ctx, "exp_bad_holdout_ids") == 1

    exposures =
      for e <- pending_exposures(ctx),
          do: {e.id, e.name, e.unit, e.variant}

    assert exposures == [
             {11, "holdout_a", "session_id", 0},
             {12, "holdout_b", "session_id", 1},
             {2, "exp_covered_b", "user_id", 1},
             {12, "holdout_b", "user_id", 1},
             {3, "exp_bad_holdout_ids", "session_id", 1}
           ]

    data = Context.data(ctx)
    assert Enum.map(data.experiments, & &1.holdout_ids) == [[11, 12], [12, 99], nil]
    assert Enum.map(data.experiments, & &1.holdout_type) == ["full", nil, nil]
    assert Enum.map(data.holdouts, & &1.id) == [11, 12, 14, 15]
    assert Enum.find(data.holdouts, &(&1.id == 14)).split == []
    assert %{seed_hi: 0, seed_lo: 0, iteration: 0} = Enum.find(data.holdouts, &(&1.id == 15))

    assert log.() == []
  end

  # A 400,000-hour period from 1978-05-15T08:00Z, as in the cross-SDK
  # scenarios: now is in period 1 until 2069.
  @start_at 263_980_800_000
  @period_ms 1_440_000_000_000

  defp switchback(id, name, extra) do
    experiment(id, name, nil, %{
      "unitType" => "store_id",
      "randomizationType" => "switchback",
      "switchbackClusters" => %{"store_id" => "city"},
      "switchbackStartAt" => @start_at,
      "switchbackPeriodMs" => @period_ms
    })
    |> Map.merge(extra)
  end

  # Only a switchback reads the switchback fields: another experiment keeps
  # the randomizationType it was sent and leaves them nil, as in 1.0.0.
  test "a unit experiment keeps its randomizationType and reads no switchback field" do
    fields = %{
      "switchbackClusters" => %{"store_id" => "city"},
      "switchbackClusterValues" => ["a"],
      "switchbackStartAt" => @start_at,
      "switchbackPeriodMs" => @period_ms,
      "switchbackDesignType" => "balanced_block",
      "switchbackEstimand" => "global_average_treatment_effect"
    }

    for {type, expected} <- [{"unit", "unit"}, {"future", "future"}, {nil, nil}, {7, nil}] do
      data =
        ABSmartly.Types.ExperimentData.from_map(
          experiment(1, "exp_unit", nil, Map.put(fields, "randomizationType", type))
        )

      assert data.randomization_type == expected, inspect(type)

      assert Map.take(data, [
               :switchback_clusters,
               :switchback_cluster_values,
               :switchback_start_at,
               :switchback_period_ms,
               :switchback_design_type,
               :switchback_estimand
             ])
             |> Map.values()
             |> Enum.all?(&is_nil/1),
             inspect(type)
    end
  end

  test "unknown and malformed switchback fields degrade only their own experiment, silently" do
    future = %{
      "futureSwitchback" => %{"periodMinutes" => 60, "clusters" => [1]},
      "switchbackClusterUnitType" => "store_id",
      "switchbackClusterCount" => 10,
      "switchbackClusterAttribute" => "city",
      "switchbackFutureScalar" => 1,
      "switchbackFutureArray" => [%{"x" => 1}]
    }

    malformed = [
      %{"switchbackClusters" => "city"},
      %{"switchbackClusters" => 7},
      %{"switchbackClusters" => ["city"]},
      %{"switchbackClusters" => %{"store_id" => 1}},
      %{"switchbackClusters" => %{"store_id" => %{"path" => "city"}}},
      %{"switchbackClusterValues" => "city-a"},
      %{"switchbackStartAt" => "0"},
      %{"switchbackStartAt" => 0.5},
      %{"switchbackPeriodMs" => [1]},
      %{"randomizationType" => 1},
      %{"switchbackDesignType" => %{}},
      %{"switchbackEstimand" => 1},
      %{
        "switchbackBurnInDurationMs" => "1",
        "switchbackBurnOutDurationMs" => [1],
        "switchbackCarryoverDurationMs" => 0.5
      }
    ]

    experiments =
      [switchback(1, "sb_future", future), experiment(2, "exp_unit", nil, future)] ++
        for {extra, i} <- Enum.with_index(malformed), do: switchback(10 + i, "sb_bad_#{i}", extra)

    {log, ctx} =
      log_events_of_self_and_context(fn ->
        ctx =
          start_context(%{"experiments" => experiments}, %{
            "store_id" => @session,
            "session_id" => @session
          })

        :ok = Context.set_attribute(ctx, "city", "city-a")
        ctx
      end)

    assert Context.is_ready?(ctx)

    seed = Bitwise.bor(Bitwise.bsl(55_006_150, 32), 47_189_152)
    expected = ABSmartly.Switchback.Assigner.assign("city-a", 1, seed, 3)

    assert Context.treatment(ctx, "sb_future") == expected
    assert Context.treatment(ctx, "exp_unit") == normal_variant()

    # A misread field is treated as missing: an ineligible control (variant
    # 0, no exposure), or for `randomizationType` a unit experiment; never a
    # crash or a guessed cluster. A misread design type only takes part in
    # the epoch identity, so that experiment still serves the draw.
    for i <- 0..(length(malformed) - 1), i not in [9, 10, 11, 12] do
      assert Context.treatment(ctx, "sb_bad_#{i}") == 0, inspect(Enum.at(malformed, i))
    end

    assert Context.treatment(ctx, "sb_bad_9") ==
             VariantAssigner.assign(
               Utils.hash_unit(@session),
               [0.34, 0.33, 0.33],
               55_006_150,
               47_189_152
             )

    assert Context.treatment(ctx, "sb_bad_10") == expected
    # Analysis-only fields: a misread estimand or duration still serves.
    assert Context.treatment(ctx, "sb_bad_11") == expected
    assert Context.treatment(ctx, "sb_bad_12") == expected
    experiments = Context.data(ctx).experiments
    assert experiments |> Enum.at(12) |> Map.get(:switchback_design_type) == nil
    assert experiments |> Enum.at(13) |> Map.get(:switchback_estimand) == nil

    assert experiments
           |> Enum.at(14)
           |> Map.take([
             :switchback_burn_in_duration_ms,
             :switchback_burn_out_duration_ms,
             :switchback_carryover_duration_ms
           ]) == %{
             switchback_burn_in_duration_ms: nil,
             switchback_burn_out_duration_ms: nil,
             switchback_carryover_duration_ms: nil
           }

    assert pending_exposures(ctx) |> Enum.map(& &1.name) ==
             ["sb_future", "exp_unit", "sb_bad_9", "sb_bad_10", "sb_bad_11", "sb_bad_12"]

    assert log.() == []
  end

  # Also captures the context's events from its init on.
  defp log_events_of_self_and_context(fun) do
    test_pid = self()
    {:ok, events} = Agent.start_link(fn -> [] end)
    pids = :ets.new(:log_pids, [:public, :set])
    :ets.insert(pids, {test_pid})
    id = :"holdout_log_#{System.unique_integer([:positive])}"

    :ok =
      :logger.add_handler(id, __MODULE__.LogSink, %{
        level: :warning,
        config: %{events: events, pids: pids}
      })

    on_exit(fn -> :logger.remove_handler(id) end)

    ctx = fun.()

    {fn ->
       # A synchronous call, so the context's earlier logging has run.
       :sys.get_state(ctx)
       :logger.remove_handler(id)
       Agent.get(events, &Enum.reverse/1)
     end, ctx}
  end

  defmodule LogSink do
    @moduledoc false
    # Runs in the logging process: an event counts when that process, or the
    # process that started it, is the test's.
    def log(%{level: level, msg: msg}, %{config: %{events: events, pids: pids}}) do
      if :ets.info(pids) != :undefined and
           Enum.any?([self() | Process.get(:"$ancestors", [])], &:ets.member(pids, &1)),
         do: Agent.update(events, &[{level, msg} | &1])
    end
  end

  defp pending_exposures(ctx), do: :sys.get_state(ctx).exposures |> Enum.reverse()
end
