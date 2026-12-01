defmodule ABSmartly.Test.LogProbeTest do
  use ExUnit.Case, async: true

  alias ABSmartly.Test.LogProbe
  require Logger

  test "overlapping probes leave Logger's handler configuration unchanged" do
    handlers = :logger.get_handler_ids() |> Enum.sort()
    parent = self()

    for _ <- 1..100 do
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
      for {pid, ref} <- workers, do: assert_receive({:DOWN, ^ref, :process, ^pid, :normal}, 2000)
    end

    assert Enum.sort(:logger.get_handler_ids()) == handlers
    assert {:ok, _} = :logger.get_handler_config(LogProbe)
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
    refute Enum.any?(:ets.tab2list(LogProbe), fn {_ref, owner, _pids} -> owner == self() end)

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
    refute Enum.any?(:ets.tab2list(LogProbe), fn {_ref, owner, _pids} -> owner == pid end)
  end

  defp await_removed(pid, remaining) do
    if pid in LogProbe.subscribers() do
      assert remaining > 0
      Process.sleep(5)
      await_removed(pid, remaining - 1)
    end
  end
end
