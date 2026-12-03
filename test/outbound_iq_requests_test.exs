defmodule ExWapp.Session.Outbound.IQRequestsTest do
  use ExUnit.Case, async: true

  alias ExWapp.Binary
  alias ExWapp.Session.Outbound.IQRequests
  alias ExWapp.Signal.SessionStore
  alias ExWapp.Store.Memory

  setup do
    store = Memory.new()

    on_exit(fn ->
      if Process.alive?(store.agent), do: Memory.stop(store)
    end)

    {:ok, state: %{store: store, runtime_cfg: %{}}}
  end

  test "normalizes a USync transport send failure", %{state: state} do
    send_node = failing_send_node(self())

    assert {:error, {:usync_send_failed, {:error, :closed}}} =
             IQRequests.query_devices(
               state,
               ["15550001111@s.whatsapp.net"],
               send_node
             )

    assert_receive {:outbound_iq, %Binary.Node{tag: "iq"}}
  end

  test "normalizes a group-info transport send failure", %{state: state} do
    send_node = failing_send_node(self())

    assert {:error, {:group_info_send_failed, {:error, :closed}}} =
             IQRequests.query_group_info(
               state,
               "120363000000000000@g.us",
               send_node
             )

    assert_receive {:outbound_iq, %Binary.Node{tag: "iq"}}
  end

  test "normalizes a batch prekey transport send failure", %{state: state} do
    send_node = failing_send_node(self())

    assert {:error, {:send_failed, {:error, :closed}}} =
             IQRequests.fetch_prekeys_batch(
               state,
               ["15550001111@s.whatsapp.net"],
               SessionStore.new(),
               send_node
             )

    assert_receive {:outbound_iq, %Binary.Node{tag: "iq"}}
  end

  @spec failing_send_node(pid()) :: IQRequests.send_node_fun()
  defp failing_send_node(test_pid) do
    fn node ->
      send(test_pid, {:outbound_iq, node})
      {:error, :closed}
    end
  end

  test "device and group IQs distinguish server denial from an unanswered query", %{state: state} do
    jid = "1555@s.whatsapp.net"
    group = "123@g.us"

    deny = fn node ->
      send(self(), {:prekey_error, node.attrs["id"], :denied})
      :ok
    end

    assert {:error, {:usync_query_error, :denied}} = IQRequests.query_devices(state, [jid], deny)

    assert {:error, {:group_info_query_error, :denied}} =
             IQRequests.query_group_info(state, group, deny)

    state = %{state | runtime_cfg: %{iq: %{usync_timeout_ms: 1, group_info_timeout_ms: 1}}}
    assert {:error, :usync_timeout} = IQRequests.query_devices(state, [jid], fn _ -> :ok end)

    assert {:error, :group_info_timeout} =
             IQRequests.query_group_info(state, group, fn _ -> :ok end)
  end
end
