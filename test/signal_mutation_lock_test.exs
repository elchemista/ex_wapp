defmodule ExWapp.SignalMutationLockTest do
  use ExUnit.Case, async: true

  alias ExWapp.Signal.MutationLock

  test "releases a mutation key when its owner crashes" do
    test_pid = self()
    key = {:crash_recovery, make_ref()}

    holder =
      spawn(fn ->
        MutationLock.with_lock(key, fn ->
          send(test_pid, {:mutation_lock_held, self()})

          receive do
            :finish -> :ok
          end
        end)
      end)

    on_exit(fn ->
      if Process.alive?(holder), do: Process.exit(holder, :kill)
    end)

    assert_receive {:mutation_lock_held, ^holder}

    waiter = Task.async(fn -> MutationLock.with_lock(key, fn -> :acquired_after_crash end) end)
    assert lock_has_waiter?(key)

    Process.exit(holder, :kill)
    assert Task.await(waiter) == :acquired_after_crash
  end

  defp lock_has_waiter?(key, attempts \\ 100)

  defp lock_has_waiter?(_key, 0), do: false

  defp lock_has_waiter?(key, attempts) do
    state = :sys.get_state(MutationLock)

    case Map.get(state.locks, key) do
      %{waiting: waiting} ->
        if :queue.is_empty(waiting) do
          Process.sleep(1)
          lock_has_waiter?(key, attempts - 1)
        else
          true
        end

      _other ->
        false
    end
  end

  test "lock acquisition is reentrant for its owner and rejects a different releaser" do
    alias ExWapp.Signal.MutationLock
    key = {:test, make_ref()}

    assert :completed =
             MutationLock.with_lock(key, fn ->
               assert :ok = GenServer.call(MutationLock, {:acquire, key})

               assert {:error, :not_lock_owner} =
                        Task.async(fn -> GenServer.call(MutationLock, {:release, key}) end)
                        |> Task.await()

               MutationLock.with_lock(key, fn -> :completed end)
             end)

    assert {:error, :not_lock_owner} = GenServer.call(MutationLock, {:release, key})
  end

  test "a saturated key caps queued calls, allows unrelated keys and eventually admits the overflow" do
    key = {:saturation, make_ref()}
    parent = self()
    assert :ok = GenServer.call(MutationLock, {:acquire, key})

    waiters =
      for _ <- 1..64 do
        Task.async(fn -> MutationLock.with_lock(key, fn -> :acquired end) end)
      end

    enqueue_deadline = System.monotonic_time(:millisecond) + 2_000
    wait_for_full_queue(key, enqueue_deadline)

    contender =
      Task.async(fn ->
        send(parent, {:probe, GenServer.call(MutationLock, {:acquire, key})})
        MutationLock.with_lock(key, fn -> :retried end)
      end)

    assert_receive {:probe, :busy}
    assert :independent = MutationLock.with_lock({:unrelated, key}, fn -> :independent end)
    assert :queue.len(:sys.get_state(MutationLock).locks[key].waiting) == 64
    assert :ok = GenServer.call(MutationLock, {:release, key})
    assert Enum.all?(Task.await_many(waiters), &(&1 == :acquired))
    assert :retried = Task.await(contender)
    refute Map.has_key?(:sys.get_state(MutationLock).locks, key)
  end

  defp wait_for_full_queue(key, deadline) do
    if :queue.len(:sys.get_state(MutationLock).locks[key].waiting) < 64 do
      assert System.monotonic_time(:millisecond) < deadline
      Process.sleep(1)
      wait_for_full_queue(key, deadline)
    end
  end
end
