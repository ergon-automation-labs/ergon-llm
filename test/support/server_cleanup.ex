defmodule BotArmyLlm.Test.ServerCleanup do
  @moduledoc """
  Stops a test-owned GenServer when the test ends, without failing the test if the
  server has already gone.

  `on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)` is a race: the
  check and the stop are two steps, and a server that exits in between raises
  `(EXIT) no process` inside the on_exit handler, which ExUnit reports as a test
  failure. Seen 2026-12-16 in `node_queue_test.exs`, after the test itself had left the
  queue with no running work.

  A test that already reached its assertions should not be judged by how its cleanup
  lost a race.
  """

  @doc "Stops `pid` when the current test ends, whatever state it is in by then."
  @spec stop_on_exit(pid()) :: :ok
  def stop_on_exit(pid) when is_pid(pid) do
    ExUnit.Callbacks.on_exit(fn ->
      try do
        GenServer.stop(pid, :normal, 5_000)
      catch
        :exit, _reason -> :ok
      end
    end)
  end
end
