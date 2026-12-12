defmodule ExWapp.EtsFailureRecoveryTest do
  use ExUnit.Case, async: true
  alias ExWapp.Store
  alias ExWapp.Store.Ets
  @moduletag :tmp_dir
  @moduletag capture_log: true

  test "nested batches become durable at the outer boundary and preserve message updates", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "state.etf")
    store = Ets.new(path: path)

    try do
      :ok = Store.put(store, :marker, :before)
      before = File.read!(path)
      assert :ok = Store.begin_batch(store, :outer)
      assert :ok = Store.begin_batch(store, :inner)
      assert :ok = Store.put(store, :marker, :after)

      assert :ok =
               Store.upsert_messages(store, "chat", [
                 %{id: "a", timestamp: 1},
                 %{id: "b", timestamp: 2}
               ])

      assert :ok = Store.update_message_status(store, "chat", "a", :read)
      assert :ok = Store.finish_batch(store, :inner)
      assert File.read!(path) == before
      assert :ok = Store.finish_batch(store, :outer)
      refute File.read!(path) == before
      assert {:error, :batch_not_started} = Store.finish_batch(store, :outer)
      assert :ok = Store.close(store)
      reopened = Ets.new(path: path)

      try do
        assert Store.get(reopened, :marker) == :after
        assert {"chat", %{id: "a", status: :read}} = Store.find_message_by_id(reopened, "a")
        assert :ok = Store.delete_messages(reopened, "chat", ["a"])
        assert nil == Store.find_message_by_id(reopened, "a")
        assert {:ok, %{chat_messages: %{"chat" => [%{id: "b"}]}}} = Store.snapshot(reopened)
      after
        Store.close(reopened)
      end
    after
      Store.close(store)
    end
  end

  test "failed atomic rename leaves the last snapshot readable and a later flush recovers", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "state.etf")
    backup = Path.join(dir, "last-good.etf")
    store = Ets.new(path: path)

    try do
      assert :ok = Store.put(store, :value, "old")
      File.rename!(path, backup)
      File.mkdir!(path)
      assert {:error, _} = Store.put(store, :value, "new")
      assert Store.get(store, :value) == "new"
      previous = Ets.new(path: backup)
      assert Store.get(previous, :value) == "old"
      Store.close(previous)
      File.rmdir!(path)
      assert :ok = Store.flush(store)
      assert {:ok, %{value: "new"}} = Ets.load_path(path)
      assert Path.wildcard(path <> ".tmp*") == []
    after
      Store.close(store)
    end
  end

  test "invalid transactions and callback exceptions leave data intact and writer alive", %{
    tmp_dir: dir
  } do
    store = Ets.new(path: Path.join(dir, "state.etf"))

    try do
      :ok = Store.put(store, :value, 1)
      assert :ok = Store.transaction(store, & &1)
      assert 1 = Store.get_and_update(store, :value, 0, &{&1, &1})
      assert {:error, _} = Store.transaction(store, fn _ -> :invalid end)
      assert {:error, _} = Store.get_and_update(store, :value, 0, fn _ -> :invalid end)
      assert {:error, _} = Store.update(store, :value, 0, fn _ -> raise "updater failed" end)
      assert {:error, _} = Store.update(store, :value, 0, fn _ -> throw(:aborted) end)
      assert {:error, _} = Store.read(store, fn _ -> exit(:read_aborted) end)
      assert Store.get(store, :value) == 1
      assert Process.alive?(store.writer)
      assert :ok = Store.update_message_status(store, "missing", "id", :read)
      assert :ok = Store.delete_messages(store, "missing", ["id"])
    after
      Store.close(store)
    end

    assert {:error, :store_closed} = Store.load(store)
    assert Ets.get(store, :value, :closed) == :closed
    assert :ok = Store.close(store)
  end

  test "device cache and Signal references survive serialization independently of chat payloads",
       %{tmp_dir: dir} do
    path = Path.join(dir, "state.etf")
    store = Ets.new(path: path)
    cache = %{"1555@s.whatsapp.net" => %{devices: %{"1555:1@s.whatsapp.net" => 123}}}

    try do
      assert :ok = Store.persist_device_cache(store, cache)
      assert Ets.get(store, :device_cache) == cache
      assert ExWapp.Signal.SessionStore.store?(Ets.get(store, :signal_sessions))
      assert :ok = Store.upsert_messages(store, "chat", [%{id: "one", timestamp: 1}])
      assert :ok = Store.persist_signal_sessions(store, ExWapp.Signal.SessionStore.new())
    after
      Store.close(store)
    end

    reopened = Ets.new(path: path)

    try do
      assert Store.load_device_cache(reopened) == cache
      assert [%{id: "one"}] = Store.list_messages(reopened, "chat")
      assert :ok = Store.clear(reopened)
      assert :ok = Store.clear(reopened)
      assert Store.load_device_cache(reopened) == %{}
      assert [] == Store.list_messages(reopened, "chat")
    after
      Store.close(reopened)
    end
  end

  test "corrupted on-disk snapshots fail explicitly instead of resetting identity", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "corrupt.etf")
    File.write!(path, <<0, 1, 2, 3>>)
    assert_raise RuntimeError, ~r/failed to load/, fn -> Ets.new(path: path) end
    assert File.read!(path) == <<0, 1, 2, 3>>
  end

  test "failed callbacks leave both built-in stores usable and unchanged", %{tmp_dir: dir} do
    for store <- [Store.Memory.new(), Ets.new(path: Path.join(dir, "callbacks"))] do
      try do
        assert :ok = Store.put(store, :counter, 42)

        assert {:error, {:store_read_failed, {:throw, :cancel}}} =
                 Store.read(store, fn _ -> throw(:cancel) end)

        for mutate <- [
              &Store.update(store, :counter, 0, &1),
              &Store.get_and_update(store, :counter, 0, &1),
              &Store.transaction(store, &1)
            ] do
          assert {:error, {:store_mutation_failed, {:exit, :cancel}}} =
                   mutate.(fn _ -> exit(:cancel) end)

          assert {:error, {:store_mutation_failed, %ArgumentError{}}} =
                   mutate.(fn _ -> raise ArgumentError end)

          assert Store.get(store, :counter) == 42
        end

        assert :ok = Store.update(store, :counter, 0, &(&1 + 1))
        assert Store.get(store, :counter) == 43
      after
        Store.close(store)
      end
    end
  end

  test "invalid writes and clear callbacks cannot discard an unflushed batch", %{tmp_dir: dir} do
    alias ExWapp.Store.Ets.Writer
    path = Path.join(dir, "state")
    store = Ets.new(path: path)

    try do
      :ok = Store.begin_batch(store, :history)
      :ok = Store.put(store, :marker, :pending)

      assert {:error, {:invalid_store_mutation_result, :unexpected}} =
               Writer.mutate(store.writer, fn -> :unexpected end)

      assert {:error, {:invalid_store_clear_result, false}} =
               Writer.clear(store.writer, fn -> false end)

      assert {:error, {:store_clear_failed, {:throw, :abort}}} =
               Writer.clear(store.writer, fn -> throw(:abort) end)

      assert {:error, {:store_clear_failed, %RuntimeError{}}} =
               Writer.clear(store.writer, fn -> raise "abort" end)

      assert :ok = Store.finish_batch(store, :history)
      assert {:ok, %{marker: :pending}} = Store.Codec.decode(File.read!(path))
    after
      Store.close(store)
    end
  end

  test "failed snapshot encoding reports the error in place of a successful mutation reply", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "state")
    store = Ets.new(path: path)

    try do
      :ok = Store.put(store, :marker, :original)
      original = File.read!(path)

      assert {:error, {:unsupported_store_term, _}} =
               Store.get_and_update(store, :marker, nil, fn _ -> {:committed, self()} end)

      assert File.read!(path) == original
      :ok = Store.put(store, :marker, :recovered)
      assert {:ok, %{marker: :recovered}} = Store.Codec.decode(File.read!(path))
    after
      Store.close(store)
    end
  end

  test "failed writes can be flushed after restoring the storage directory", %{tmp_dir: dir} do
    parent = Path.join(dir, "mount")
    path = Path.join(parent, "state")
    store = Ets.new(path: path)

    try do
      File.rmdir!(parent)
      assert {:error, :enoent} = Store.put(store, :marker, :pending)
      File.mkdir_p!(parent)
      assert :ok = Store.flush(store)
      assert {:ok, %{marker: :pending}} = Store.Codec.decode(File.read!(path))

      File.rm!(path)
      File.mkdir!(path)
      assert {:error, reason} = Store.clear(store)
      assert reason in [:eisdir, :eperm, :eacces]
      assert Process.alive?(store.writer)
    after
      Store.close(store)
    end
  end

  test "a truncated encoded snapshot is preserved, and a repaired snapshot can be reopened", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "state")
    {:ok, blob} = Store.Codec.encode(%{marker: :saved})
    truncated = binary_part(blob, 0, div(byte_size(blob), 2))
    File.write!(path, truncated)
    assert_raise RuntimeError, ~r/invalid_store_blob/, fn -> Ets.new(path: path) end
    assert File.read!(path) == truncated
    File.write!(path, blob)
    store = Ets.new(path: path)
    assert Store.get(store, :marker) == :saved
    assert :ok = Store.close(store)
  end

  test "legacy tables lacking valid data migrate to usable snapshots", %{tmp_dir: dir} do
    for entries <- [[], [data: :missing], [data: %{device_cache: :invalid}]] do
      path = Path.join(dir, "legacy-#{System.unique_integer([:positive])}")
      tab = :ets.new(:legacy, [])
      :ets.insert(tab, entries)
      :ok = :ets.tab2file(tab, String.to_charlist(path))
      :ets.delete(tab)
      store = Ets.new(path: path)

      try do
        assert Store.load_device_cache(store) == %{}
        assert Store.Codec.encoded?(File.read!(path))
        assert :ok = Store.put(store, :marker, :saved)
      after
        Store.close(store)
      end
    end
  end
end
