defmodule ABSmartly.Test.LogProbeTest do
  use ExUnit.Case, async: true

  alias ABSmartly.Test.LogProbe
  require Logger

  # Async-safe: checks only the probe's own handler and subscriptions, not
  # the global handler list that other tests may legitimately change.
  test "overlapping probes keep the probe handler and leave no subscriptions" do
    {:ok, config} = :logger.get_handler_config(LogProbe)
    parent = self()

    seen =
      for _ <- 1..100, reduce: [] do
        seen ->
          workers =
            for _ <- 1..2 do
              spawn_monitor(fn ->
                LogProbe.with_probe(self(), fn ->
                  send(parent, {:ready, self()})

                  receive do
                    :go -> :ok
                  end

                  Logger.warning("probe overlap")

                  receive do
                    {:probe_log, _} -> :ok
                  after
                    1000 -> exit(:missing_log)
                  end
                end)
              end)
            end

          for {pid, _} <- workers, do: assert_receive({:ready, ^pid})
          for {pid, _} <- workers, do: send(pid, :go)

          for {pid, ref} <- workers,
              do: assert_receive({:DOWN, ^ref, :process, ^pid, :normal}, 2000)

          Enum.map(workers, &elem(&1, 0)) ++ seen
      end

    assert :logger.get_handler_config(LogProbe) == {:ok, config}

    assert length(seen) == 200
    subscribers = LogProbe.subscribers()
    for pid <- seen, do: refute(pid in subscribers)
    Logger.flush()
  end

  test "a foreign process is excluded and a killed subscriber is removed" do
    parent = self()

    LogProbe.with_probe(self(), fn ->
      {pid, ref} =
        spawn_monitor(fn ->
          Logger.warning("foreign probe")
          send(parent, :foreign_done)
        end)

      assert_receive :foreign_done
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      refute_received {:probe_log, _}
      Logger.warning("own probe")
      assert_receive {:probe_log, event}
      assert LogProbe.message(event) == "own probe"
    end)

    refute self() in LogProbe.subscribers()

    assert_raise RuntimeError, fn -> LogProbe.with_probe(self(), fn -> raise "probe body" end) end
    refute self() in LogProbe.subscribers()

    {pid, ref} =
      spawn_monitor(fn ->
        LogProbe.with_probe(self(), fn ->
          send(parent, {:subscribed, self()})
          Process.sleep(:infinity)
        end)
      end)

    assert_receive {:subscribed, ^pid}
    assert pid in LogProbe.subscribers()
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    await_removed(pid, 100)
  end

  # message/1 also renders an OTP report that Elixir has not translated (as
  # when the translator is off), with its values intact.
  test "message renders an untranslated OTP report" do
    report = %{
      label: {:gen_server, :terminate},
      name: self(),
      reason: :marker_reason,
      last_message: :m,
      state: :s,
      log: [],
      client_info: :undefined,
      process_label: :undefined
    }

    event = %{
      level: :error,
      msg: {:report, report},
      meta: %{report_cb: &:gen_server.format_log/2}
    }

    assert LogProbe.message(event) =~ "marker_reason"
  end

  defp await_removed(pid, remaining) do
    if pid in LogProbe.subscribers() do
      assert remaining > 0
      Process.sleep(5)
      await_removed(pid, remaining - 1)
    end
  end
end
