defmodule ExWapp.HistoryCursorTest do
  use ExUnit.Case, async: true

  alias ExWapp.{Error, Store, Testing}
  alias ExWapp.Client.Transport.Session
  alias ExWapp.Store.MessageTable

  @jid "100@lid"
  @messages [
    %{id: "a", timestamp: 0},
    %{id: "b", timestamp: 10},
    %{id: "c", timestamp: 10},
    %{id: "d", timestamp: 11}
  ]

  setup do
    client = Testing.new()
    on_exit(fn -> Store.Memory.stop(client.store) end)
    :ok = Store.upsert_messages(client.store, @jid, @messages)
    :ok = Store.upsert_messages(client.store, "200@lid", [%{id: "b", timestamp: 20}])
    %{client: client}
  end

  test "offline and session clients look up IDs within one chat", %{client: client} do
    for transport <- [Testing, Session] do
      target = %{client | transport: transport}
      assert {:ok, %{id: "b", timestamp: 10}} = ExWapp.get_message(target, @jid, "b")
      assert {:ok, %{id: "b", timestamp: 20}} = ExWapp.get_message(target, "200@lid", "b")
      assert {:ok, nil} = ExWapp.get_message(target, @jid, "absent")
    end

    unsupported = %{client | transport: ExWapp.Client.Transport.Noop}

    assert {:error, %Error{operation: :get_message, reason: :unsupported_operation}, _} =
             ExWapp.get_message(unsupported, @jid, "b")
  end

  test "new arrivals and a deleted cursor do not move the next page", %{client: client} do
    client = %{client | transport: Session}
    assert {:ok, [%{id: "d"}, %{id: "c"} = last]} = ExWapp.get_messages(client, @jid, limit: 2)
    :ok = Store.upsert_messages(client.store, @jid, [%{id: "e", timestamp: 12}])
    :ok = Store.delete_messages(client.store, @jid, ["c"])

    assert {:ok, [%{id: "b"}, %{id: "a"}]} = ExWapp.get_messages(client, @jid, cursor: last)
    assert {:ok, []} = ExWapp.get_messages(client, @jid, cursor: {0, "a"})
    assert {:ok, nil} = ExWapp.get_message(client, @jid, "c")
  end

  test "streams stay lazy and apply offsets after the cursor in either order", %{client: client} do
    assert {:ok, stream} = ExWapp.stream_messages(client, @jid, cursor: {10, "b"})
    :ok = Store.upsert_messages(client.store, @jid, [%{id: "e", timestamp: 12}])
    assert Enum.map(stream, & &1.id) == ["c", "d", "e"]

    assert {:ok, [%{id: "d"}]} =
             ExWapp.get_messages(client, @jid,
               order: :oldest_first,
               cursor: {10, "b"},
               offset: 1,
               limit: 1
             )

    assert {:ok, page} =
             ExWapp.all_messages(client, @jid,
               order: :newest_first,
               cursor: {11, "d"},
               offset: 1,
               limit: 1
             )

    assert [%{id: "b"}] = Enum.to_list(page)
    assert {:ok, []} = ExWapp.get_messages(client, @jid, cursor: {10, "b"}, limit: 0)
    assert {:ok, []} = ExWapp.get_messages(client, @jid, order: :oldest_first, offset: 100)
  end

  test "a malformed cursor never silently replays the first page", %{client: client} do
    for cursor <- [%{id: "a"}, {-1, "b"}, {1, ""}, {2, nil}, "c"] do
      assert {:error, %Error{phase: :validation, reason: :invalid_cursor}, _} =
               ExWapp.get_messages(client, @jid, cursor: cursor)

      assert {:error, %Error{phase: :validation, reason: :invalid_cursor}, _} =
               ExWapp.stream_messages(client, @jid, cursor: cursor)
    end

    assert MessageTable.list(client.store.message_table, @jid, cursor: :invalid) == []
  end

  test "resuming after every row agrees with an offset across ties and adjacent chats" do
    messages = for n <- 1..40, do: %{id: Integer.to_string(n), timestamp: div(n, 5)}
    table = MessageTable.new(%{"a" => messages, "b" => messages, "c" => messages})

    for order <- [:oldest_first, :newest_first] do
      all = MessageTable.list(table, "b", order: order, limit: :all)

      for {message, index} <- Enum.with_index(all, 1) do
        expected = Enum.slice(all, index, 7)
        assert MessageTable.list(table, "b", order: order, cursor: message, limit: 7) == expected
        assert MessageTable.list(table, "b", order: order, offset: index, limit: 7) == expected
      end
    end
  end
end
