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

  # Logger handlers run in the logging process before it replies (or exits),
  # so every forwarded message is already in the mailbox: no quiet period.
  defp collect(acc) do
    receive do
      {:probe_log, event} -> collect([LogProbe.message(event) | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp assert_redacted(messages, expected) do
    assert Enum.any?(messages, &(&1 =~ expected)), inspect(messages)
    refute Enum.any?(messages, &(&1 =~ @marker)), inspect(messages)
  end

  test "malformed and non-object variant configs" do
    for {config, expected} <- [
          {~s({"#{@marker}": ), ~s(Failed to parse variant config JSON of experiment "exp")},
          {~s(["#{@marker}"]),
           ~s(Variant config of experiment "exp" is valid JSON but not an object)}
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

    assert_redacted(messages, ~s(Failed to parse audience JSON of experiment "exp"))
  end

  test "a malformed JSON custom field" do
    field = %{"name" => "f", "type" => "json", "value" => ~s({"#{@marker}": )}
    ctx = start([experiment(%{"customFieldValues" => [field]})])
    messages = logged([ctx], fn -> Context.custom_field_value(ctx, "exp", "f") end)
    assert_redacted(messages, ~s(Failed to parse custom field "f" of experiment "exp" as JSON))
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

  test "an unknown operator, and invalid, over-long and slow regex patterns" do
    filter = fn expr -> %{"filter" => [expr]} end
    attrs = [%{"name" => "text", "value" => String.duplicate("a", 30) <> @marker}]

    messages =
      logged([self()], fn -> Matcher.evaluate(filter.(%{@marker => [1, 2]}), attrs) end)

    assert_redacted(messages, "Unknown operator in expression")

    regex = fn pattern -> filter.(%{"match" => [%{"var" => "text"}, %{"value" => pattern}]}) end

    messages = logged([self()], fn -> Matcher.evaluate(regex.("(#{@marker}"), attrs) end)
    # PCRE's wording differs across OTP releases; its position is stable.
    assert_redacted(messages, ~r/Invalid regex pattern \(missing .* at position \d+\)/)

    long = @marker <> String.duplicate("x", 1_000)
    messages = logged([self()], fn -> Matcher.evaluate(regex.(long), attrs) end)
    assert_redacted(messages, "Regex pattern too long")
  end

  # A pattern that cannot match backtracks far longer than a 0 ms budget (or,
  # on newer OTP releases, stops at PCRE's match limit), so it always times
  # out; the marker is in both the pattern and the text.
  test "a regex timeout logs neither the pattern nor the text" do
    text = String.duplicate("a", 40) <> "!" <> @marker
    pattern = "^(a|aa)+(#{@marker})$"

    messages =
      logged([self()], fn ->
        assert ABSmartly.JSONExpr.Evaluator.run_match(text, pattern, 0) == nil
      end)

    assert_redacted(messages, ~r/Regex timeout \(0ms\) on a \d+-character pattern/)
  end

  test "events that cannot be encoded" do
    messages =
      logged([self()], fn ->
        assert {:error, "Failed to encode events" <> _} =
                 ABSmartly.HTTP.Client.publish_events(
                   "http://127.0.0.1:1",
                   "k",
                   "website",
                   "production",
                   %{"goals" => [%{"properties" => %{"p" => <<0xFF>> <> @marker}}]},
                   0
                 )
      end)

    assert_redacted(messages, "Failed to encode events as JSON")
    # The encoder quotes the offending value as bytes: they must not appear.
    bytes = @marker |> :binary.bin_to_list() |> Enum.take(6) |> Enum.join(", ")
    refute Enum.any?(messages, &String.contains?(&1, bytes)), inspect(messages)
  end

  test "a failed publish on terminate" do
    ctx = start([experiment(%{})], FailingPublisher)
    :ok = Context.track(ctx, "goal", %{})
    Process.unlink(ctx)

    messages = logged([ctx], fn -> GenServer.stop(ctx, :shutdown) end)
    assert_redacted(messages, "Failed to publish on terminate")
  end

  # A crash report and :sys.get_status/1 summarize the state instead of
  # printing configuration, units or attributes.
  test "the context's status and crash report omit its state" do
    variants = [
      %{"name" => "A", "config" => nil},
      %{"name" => "B", "config" => ~s({"k":"#{@marker}"})}
    ]

    ctx = start([experiment(%{"variants" => variants})])
    :ok = Context.set_attribute(ctx, "attr", @marker)

    {:status, _, _, items} = :sys.get_status(ctx)
    refute inspect(items, limit: :infinity, printable_limit: :infinity) =~ @marker

    Process.unlink(ctx)
    ref = Process.monitor(ctx)

    messages =
      logged([ctx], fn ->
        :sys.terminate(ctx, {:crash, :test})
        assert_receive {:DOWN, ^ref, :process, ^ctx, {:crash, :test}}
      end)

    report = Enum.join(messages, "\n")
    assert report =~ "experiments: 1", report
    refute report =~ @marker
  end

  # A call that crashes the context (an attribute name that is not a string)
  # names its call in the crash report, not its arguments, and the terminate
  # log names the exception, not its reason: the other attribute's value
  # must not appear.
  test "a crashing call's arguments are not in the crash report" do
    ctx = start([experiment(%{})])
    Process.unlink(ctx)
    ref = Process.monitor(ctx)

    messages =
      logged([ctx], fn ->
        catch_exit(Context.set_attributes(ctx, [{"good", @marker}, {%{}, 1}]))
        assert_receive {:DOWN, ^ref, :process, ^ctx, _reason}
      end)

    report = Enum.join(messages, "\n")
    assert report =~ "Context terminating: Protocol.UndefinedError", report
    assert report =~ "set_attributes", report
    refute report =~ @marker
  end

  # An exception that carries the bad value (an attribute name that is a
  # map holding the marker) is reported by its module only.
  test "a crash report names the exception, not the value in it" do
    ctx = start([experiment(%{})])
    Process.unlink(ctx)
    ref = Process.monitor(ctx)

    messages =
      logged([ctx], fn ->
        catch_exit(Context.set_attribute(ctx, %{"n" => @marker}, 1))
        assert_receive {:DOWN, ^ref, :process, ^ctx, _reason}
      end)

    report = Enum.join(messages, "\n")
    assert report =~ "** (RuntimeError) Protocol.UndefinedError", report
    refute report =~ @marker
  end

  # format_status/1 gets the reason as a bare exception or as
  # {exception, stacktrace}; both keep only the exception module.
  test "format_status reduces an exception reason in either shape" do
    exception = %RuntimeError{message: @marker}

    for reason <- [exception, {exception, [{__MODULE__, :f, 0, []}]}] do
      %{reason: reduced} = Context.format_status(%{reason: reason})
      assert reduced == %RuntimeError{message: "RuntimeError"}, inspect(reason)
      refute inspect(reduced) =~ @marker
    end
  end

  # A stop with an atom reason keeps it; a raw Erlang error keeps its kind.
  test "a crash report keeps an atom reason and a raw error's kind" do
    for {reason, expected} <- [
          {:custom_stop, "** (stop) :custom_stop"},
          {{{:case_clause, @marker}, [{__MODULE__, :f, 0, []}]}, "** (stop) :case_clause"}
        ] do
      ctx = start([experiment(%{})])
      Process.unlink(ctx)
      ref = Process.monitor(ctx)

      messages =
        logged([ctx], fn ->
          :sys.terminate(ctx, reason)
          assert_receive {:DOWN, ^ref, :process, ^ctx, _}
        end)

      report = Enum.join(messages, "\n")
      assert report =~ expected, report
      refute report =~ @marker
    end
  end

  # Other termination reasons can carry data too: a raw error or exit term,
  # and a {:shutdown, term}. The terminate log and crash report name the
  # kind only.
  test "terminate reasons carrying data are logged by kind" do
    for {reason, expected} <- [
          {{:crash, @marker}, "Context terminating: abnormal exit"},
          {{:shutdown, @marker}, "Context terminating: :shutdown"}
        ] do
      ctx = start([experiment(%{})])
      Process.unlink(ctx)
      ref = Process.monitor(ctx)

      messages =
        logged([ctx], fn ->
          :sys.terminate(ctx, reason)
          assert_receive {:DOWN, ^ref, :process, ^ctx, ^reason}
        end)

      assert Enum.any?(messages, &(&1 == expected)), inspect(messages)
      refute Enum.any?(messages, &(&1 =~ @marker)), inspect(messages)
    end
  end
end
