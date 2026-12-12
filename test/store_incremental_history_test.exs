defmodule ExWapp.StoreIncrementalHistoryTest do
  use ExUnit.Case, async: true
  alias ExWapp.Store.{Ets, Memory}

  test "a failed history rollback cannot be reset through application snapshots", %{path: path} do
    store = Ets.new(path: path, history_storage: :incremental)
    reason = {:history_rollback_failed, :eio}
    :ets.insert(store.runtime_table, {:history_write_error, reason})
    assert {:error, ^reason} = Ets.persist(store, %{user: "updated"})
    assert {:error, ^reason} = Ets.transaction(store, fn _ -> %{user: "replaced"} end)
    assert {:ok, data} = Ets.load(store)
    refute Map.has_key?(data, :history_write_error)
    assert {:error, ^reason} = Ets.close(store)
  end

  test "migration refuses a conflicting or incomplete pre-history backup", %{path: path} do
    File.write!(path, "complete snapshot")
    File.write!(path <> ".pre-history", "partial")
    assert {:error, :snapshot_backup_conflict} = ExWapp.Store.FileSync.preserve_snapshot(path)
    assert File.read!(path) == "complete snapshot"
    assert File.read!(path <> ".pre-history") == "partial"
  end

  test "a globally named session can claim a store only once" do
    store = Memory.new()
    name = {__MODULE__, make_ref()}
    {:ok, session} = Agent.start_link(fn -> nil end, name: {:global, name})
    assert :ok = Agent.get(session, fn _ -> ExWapp.Store.SessionClaim.claim(store.agent) end)
    assert_raise ArgumentError, fn -> ExWapp.Store.SessionClaim.claim(store.agent) end
    Agent.stop(session)
    Memory.stop(store)
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "ex_wapp_history_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{path: Path.join(dir, "session.etf"), dir: dir}
  end

  test "incremental history survives reopen, status updates, deletes and a torn final append", %{
    path: path
  } do
    jid = "15550001111@s.whatsapp.net"
    store = Ets.new(path: path, history_storage: :incremental)

    assert :ok =
             Ets.upsert_messages(store, jid, [
               %{id: "one", timestamp: 1, text: "hello"},
               %{id: "two", timestamp: 2}
             ])

    assert :ok = Ets.update_message_status_by_id(store, "one", :delivered)
    assert :ok = Ets.delete_messages(store, jid, ["two"])
    assert :ok = Ets.close(store)
    File.write!(path <> ".history", <<0, 0, 0>>, [:append])

    reopened = Ets.new(path: path)
    assert %{text: "hello", status: :delivered} = Ets.find_message(reopened, jid, "one")
    assert Ets.find_message(reopened, jid, "two") == nil
    assert :ok = Ets.upsert_messages(reopened, jid, [%{id: "three", timestamp: 3}])
    assert :ok = Ets.close(reopened)

    final = Ets.new(path: path)
    assert %{id: "three"} = Ets.find_message(final, jid, "three")
    Ets.close(final)
  end

  test "explicit migration keeps the original snapshot and exports back to snapshot mode", %{
    path: path,
    dir: dir
  } do
    jid = "15550001111@s.whatsapp.net"
    store = Ets.new(path: path)
    Ets.upsert_messages(store, jid, [%{id: "original", timestamp: 1, text: "retained"}])
    Ets.close(store)
    original = File.read!(path)

    migrated = Ets.new(path: path, history_storage: :incremental)
    assert File.read!(path <> ".pre-history") == original
    Ets.close(migrated)
    assert {:ok, data} = Ets.load_path(path)

    clone_path = Path.join(dir, "clone.etf")
    clone = Ets.new(path: clone_path)
    assert :ok = Ets.persist(clone, data)
    Ets.close(clone)
    clone = Ets.new(path: clone_path)
    assert %{text: "retained"} = Ets.find_message(clone, jid, "original")
    refute File.exists?(clone_path <> ".history")
    Ets.close(clone)
  end

  test "startup retention does not resurrect pruned history when the limit is removed", %{
    path: path
  } do
    jid = "15550001111@s.whatsapp.net"
    store = Ets.new(path: path, history_storage: :incremental)
    Ets.upsert_messages(store, jid, for(i <- 1..3, do: %{id: "m#{i}", timestamp: i}))
    Ets.close(store)

    bounded = Ets.new(path: path, max_messages_per_chat: 1)
    Ets.close(bounded)
    reopened = Ets.new(path: path)
    assert Enum.map(Ets.stream_messages(reopened, jid, []), & &1.id) == ["m3"]
    Ets.close(reopened)
  end

  test "the path lock rejects aliases and is released on close", %{path: path, dir: dir} do
    store = Ets.new(path: path)
    Ets.persist(store, %{paired: true})
    alias_path = Path.join(dir, "alias.etf")
    File.ln_s!(path, alias_path)
    assert_raise RuntimeError, fn -> Ets.new(path: alias_path) end
    Ets.close(store)
    reopened = Ets.new(path: alias_path)
    Ets.close(reopened)
  end

  test "ID index follows replacement, multiple chats, deletions and memory-store shutdown" do
    store = Memory.new()
    a = "1@s.whatsapp.net"
    b = "2@s.whatsapp.net"
    Memory.upsert_messages(store, a, [%{id: "same", timestamp: 1}])
    Memory.upsert_messages(store, a, [%{id: "same", timestamp: 2, text: "replacement"}])
    Memory.upsert_messages(store, b, [%{id: "same", timestamp: 3}])
    Memory.update_message_status_by_id(store, "same", :read)
    assert %{timestamp: 2, status: :read} = Memory.find_message(store, a, "same")
    assert %{status: :read} = Memory.find_message(store, b, "same")
    Memory.update_message_status_by_id(store, "same", :failed)
    assert %{status: :read} = Memory.find_message(store, b, "same")
    Memory.delete_chat_messages(store, a)
    assert {^b, %{id: "same"}} = Memory.find_message_by_id(store, "same")
    table = store.message_table.id_index_table
    Memory.stop(store)
    assert :ets.info(table) == :undefined
  end

  @tag :tmp_dir
  test "history replay distinguishes truncation, corrupt records and invalid headers", %{
    tmp_dir: dir
  } do
    alias ExWapp.Store.{HistoryLog, Codec, MessageTable}
    path = Path.join(dir, "replay")
    table = MessageTable.new()
    magic = "EXWAPPH1\n"
    assert {:error, :enoent} = HistoryLog.load(path, table, false)
    File.write!(path, "other")
    assert {:error, :invalid_history_log} = HistoryLog.load(path, table)

    for partial <- [<<5::32, 0::32>>, <<5::32, 0::32, 1, 2>>] do
      File.write!(path, magic <> partial)
      assert :ok = HistoryLog.load(path, table, false)
      assert File.read!(path) == magic <> partial
      assert :ok = HistoryLog.load(path, table)
      assert File.read!(path) == magic
    end

    File.write!(path, magic <> <<134_217_729::32, 0::32>>)
    assert {:error, :history_record_too_large} = HistoryLog.load(path, table)
    {:ok, payload} = Codec.encode(%{changes: [{"chat", "id", %{id: "different"}}]})
    File.write!(path, [magic, <<byte_size(payload)::32, :erlang.crc32(payload)::32>>, payload])
    assert {:error, :corrupt_history_record} = HistoryLog.load(path, table)
    assert MessageTable.list(table, "chat") == []
  end

  @tag :tmp_dir
  test "failed appends retain the previous log and can be retried after correcting the message",
       %{tmp_dir: dir} do
    alias ExWapp.Store.{HistoryLog, MessageTable}
    path = Path.join(dir, "writes")
    table = MessageTable.new(%{}, track_changes: true)
    assert {:ok, baseline} = HistoryLog.compact(path, table)
    previous = File.read!(path)
    :ok = MessageTable.upsert(table, "chat", [%{id: "bad", timestamp: 1, text: self()}])
    assert {:error, {:unsupported_store_term, _}} = HistoryLog.flush(path, table, baseline)
    assert File.read!(path) == previous
    assert :ets.info(table.dirty_table, :size) == 1
    assert {:error, :enoent} = HistoryLog.flush(Path.join(dir, "absent/writes"), table, baseline)
    assert {:error, :enoent} = HistoryLog.compact(Path.join(dir, "absent/writes"), table)
    assert Path.wildcard(path <> ".tmp.*") == []
    :ok = MessageTable.upsert(table, "chat", [%{id: "bad", timestamp: 1, text: "corrected"}])
    assert {:ok, ^baseline} = HistoryLog.flush(path, table, baseline)
    replayed = MessageTable.new()
    assert :ok = HistoryLog.load(path, replayed)
    assert %{text: "corrected"} = MessageTable.find(replayed, "chat", "bad")
  end

  @tag :tmp_dir
  test "snapshot backup preserves the first contents across retries and conflicts", %{
    tmp_dir: dir
  } do
    alias ExWapp.Store.FileSync
    path = Path.join(dir, "account")
    assert :ok = FileSync.preserve_snapshot(path)
    File.write!(path, "first")
    assert :ok = FileSync.preserve_snapshot(path)
    assert :ok = FileSync.preserve_snapshot(path)
    File.write!(path, "next")
    assert {:error, :snapshot_backup_conflict} = FileSync.preserve_snapshot(path)
    assert File.read!(path <> ".pre-history") == "first"
    assert Path.wildcard(path <> ".pre-history.*.tmp") == []
    assert {:error, :enoent} = FileSync.directory(Path.join(dir, "missing/account"))
    assert {:error, :eisdir} = FileSync.preserve_snapshot(dir)
  end

  @tag :tmp_dir
  test "a path lock stops orphaned flushes before it releases the store", %{tmp_dir: dir} do
    alias ExWapp.Store.PathLock
    path = Path.join(dir, "account")
    {:ok, lock} = PathLock.start(path)
    owner = spawn(fn -> Process.sleep(:infinity) end)
    flush = spawn(fn -> Process.sleep(:infinity) end)
    lock_ref = Process.monitor(lock)
    flush_ref = Process.monitor(flush)
    :ok = PathLock.attach(lock, owner)
    :ok = PathLock.watch_flush(lock, flush)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^flush_ref, :process, ^flush, :killed}
    assert_receive {:DOWN, ^lock_ref, :process, ^lock, :normal}
    assert :ok = PathLock.release(lock)
    assert :ok = PathLock.release(nil)
    File.ln_s!(path, path)
    assert_raise ArgumentError, ~r/symlink cycle/, fn -> PathLock.canonical(path) end
  end

  test "clear removes the incremental history as well as the snapshot", %{path: path} do
    store = Ets.new(path: path, history_storage: :incremental)
    :ok = Ets.upsert_messages(store, "chat", [%{id: "before", timestamp: 1}])
    size = File.stat!(store.history_path).size
    assert :ok = Ets.clear(store)
    assert File.stat!(store.history_path).size < size
    :ok = Ets.upsert_messages(store, "chat", [%{id: "after", timestamp: 2}])
    :ok = Ets.close(store)
    reopened = Ets.new(path: path, history_storage: :incremental)
    assert [%{id: "after"}] = ExWapp.Store.list_messages(reopened, "chat")
    :ok = Ets.close(reopened)
  end

  test "history log failures retain pending messages for a later flush", %{path: path} do
    store = Ets.new(path: path, history_storage: :incremental)
    backup = store.history_path <> ".bak"
    File.rename!(store.history_path, backup)
    File.mkdir!(store.history_path)
    assert {:error, :eisdir} = Ets.upsert_messages(store, "chat", [%{id: "retry", timestamp: 1}])

    assert {:error, :eisdir} =
             ExWapp.Store.HistoryLog.compact(store.history_path, store.message_table)

    assert Path.wildcard(store.history_path <> ".tmp.*") == []
    File.rmdir!(store.history_path)
    File.rename!(backup, store.history_path)
    assert :ok = ExWapp.Store.flush(store)
    :ok = Ets.close(store)
    reopened = Ets.new(path: path, history_storage: :incremental)
    assert [%{id: "retry"}] = ExWapp.Store.list_messages(reopened, "chat")
    :ok = Ets.close(reopened)
  end
end
