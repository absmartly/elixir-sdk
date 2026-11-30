defmodule ABSmartly.Switchback.JsonWorkTest do
  use ExUnit.Case, async: false

  alias ABSmartly.Switchback.Json

  test "ordinary payloads do not recursively walk decoded objects" do
    Code.ensure_loaded!(Json)

    body =
      Jason.encode!(%{
        "experiments" => [%{"id" => 1, "variants" => [%{"config" => %{"nested" => [1, 2, 3]}}]}],
        "future" => %{"deep" => [%{"object" => true}]}
      })

    assert_walk_calls(body)

    assert_walk_calls(
      ~s({"experiments":[{"name":"\\u00e9","variants":[{"config":{"nested":[1,2,3]}}]}]})
    )
  end

  # A variant config holding an experiments list with switchbackClusters is
  # customer data, so it never triggers the second, ordered decode.
  test "clusters inside a variant config do not trigger the ordered decode" do
    Code.ensure_loaded!(Json)

    body =
      ~s({"experiments":[{"id":1,"variants":[{"config":) <>
        ~s({"experiments":[{"switchbackClusters":{"z":"1","a":"2"}}]}}]}]})

    parent = self()

    worker =
      spawn(fn ->
        receive do
          {:decode, text} -> send(parent, {:decoded, Json.decode(text)})
        end
      end)

    :erlang.trace(worker, true, [:call, {:tracer, self()}])
    :erlang.trace_pattern({Json, :normalize, 1}, true, [:local])

    try do
      send(worker, {:decode, body})
      assert_receive {:decoded, {:ok, _}}
      await_traces(worker)
    after
      :erlang.trace_pattern({Json, :normalize, 1}, false, [:local])
    end

    refute_received {:trace, _, :call, {Json, :normalize, _}}
  end

  # A body without switchbackClusters is decoded once, by Jason.decode/1
  # with no options (no per-key callback), whether or not it has escapes.
  test "a body without switchbackClusters is decoded once, with no options" do
    Code.ensure_loaded!(Json)
    plain = Jason.encode!(%{"experiments" => [%{"id" => 1, "name" => "e"}]})
    escaped = ~s({"experiments":[{"id":1,"name":"\\u00e9"}]})

    for body <- [plain, escaped] do
      assert decode_calls(body) == [{Jason, :decode, [body, []]}]
    end

    assert Json.decode(plain) == Jason.decode(plain)
    assert Json.decode(escaped) == Jason.decode(escaped)
  end

  defp decode_calls(body) do
    parent = self()
    mfas = [{Jason, :decode, 2}]

    worker =
      spawn(fn ->
        receive do
          {:decode, text} -> send(parent, {:decoded, Json.decode(text)})
        end
      end)

    :erlang.trace(worker, true, [:call, {:tracer, self()}])
    for mfa <- mfas, do: :erlang.trace_pattern(mfa, true, [:local])

    try do
      send(worker, {:decode, body})
      assert_receive {:decoded, {:ok, _}}
      await_traces(worker)
    after
      for mfa <- mfas, do: :erlang.trace_pattern(mfa, false, [:local])
    end

    collect_calls([])
  end

  defp collect_calls(calls) do
    receive do
      {:trace, _, :call, call} -> collect_calls([call | calls])
    after
      0 -> Enum.reverse(calls)
    end
  end

  defp assert_walk_calls(body) do
    parent = self()

    worker =
      spawn(fn ->
        receive do
          {:decode, text} -> send(parent, {:decoded, Json.decode(text)})
        end
      end)

    :erlang.trace(worker, true, [:call, {:tracer, self()}])
    :erlang.trace_pattern({Json, :clusters_present?, 1}, true, [:local])

    try do
      send(worker, {:decode, body})
      assert_receive {:decoded, {:ok, _}}
      await_traces(worker)
    after
      :erlang.trace_pattern({Json, :clusters_present?, 1}, false, [:local])
    end

    calls = collect_ordered_walk_calls(0)
    # One check of the top-level object; a recursive walk would make this
    # visit every decoded object.
    assert calls == 1
  end

  defp collect_ordered_walk_calls(count) do
    receive do
      {:trace, _, :call, {Json, :clusters_present?, [_]}} ->
        collect_ordered_walk_calls(count + 1)
    after
      0 -> count
    end
  end

  # Trace messages are not ordered with the worker's reply, so wait until
  # every trace message the worker generated has been delivered.
  defp await_traces(worker) do
    ref = :erlang.trace_delivered(worker)

    receive do
      {:trace_delivered, ^worker, ^ref} -> :ok
    end
  end
end
