defmodule ExWapp.Session.Worker.NodeHandlerTest do
  use ExUnit.Case, async: true

  alias ExWapp.Binary
  alias ExWapp.Session.OutboundQueue
  alias ExWapp.Session.Worker.NodeHandler

  defmodule TestTransport do
    def send_node(test_pid, node) when is_pid(test_pid) do
      send(test_pid, {:transport_send, node})
      :ok
    end

    def restart_stream(_test_pid), do: :ok
  end

  test "success node starts post-auth with prekey count, passive iq, and presence" do
    state = %{
      store: ExWapp.Store.Memory.new(initial_data: %{}),
      runtime_cfg: %{},
      pending_iqs: %{},
      stats: %{messages_received: 0, errors: 0},
      prekey_count_query_id: nil,
      prekey_upload_iq_id: nil,
      pending_prekey_upload: [],
      passive_iq_id: nil,
      digest_iq_id: nil,
      post_auth_phase: :idle
    }

    {next_state, actions} =
      NodeHandler.safe_handle_node(%Binary.Node{tag: "success", attrs: %{}, content: nil}, state)

    assert is_binary(next_state.prekey_count_query_id)
    assert is_binary(next_state.passive_iq_id)
    assert next_state.post_auth_phase == :awaiting_prekey_count

    assert [
             :mark_auth_connected,
             {:send_node,
              %Binary.Node{
                tag: "iq",
                attrs: count_attrs
              }},
             {:send_node,
              %Binary.Node{
                tag: "iq",
                attrs: passive_attrs,
                content: [%Binary.Node{tag: "active"}]
              }},
             {:send_node,
              %Binary.Node{
                tag: "presence",
                attrs: %{"type" => "available"},
                content: nil
              }}
           ] = actions

    assert Map.take(count_attrs, ["type", "xmlns", "to"]) == %{
             "type" => "get",
             "xmlns" => "encrypt",
             "to" => "s.whatsapp.net"
           }

    assert Map.take(passive_attrs, ["type", "xmlns", "to"]) == %{
             "type" => "set",
             "xmlns" => "passive",
             "to" => "s.whatsapp.net"
           }
  end

  test "post-auth high-count path does not send a duplicate passive iq" do
    state = %{
      store: ExWapp.Store.Memory.new(initial_data: %{}),
      runtime_cfg: %{},
      pending_iqs: %{},
      stats: %{messages_received: 0, errors: 0},
      prekey_count_query_id: "count-1",
      prekey_upload_iq_id: nil,
      pending_prekey_upload: [],
      passive_iq_id: "passive-1",
      digest_iq_id: nil,
      post_auth_phase: :awaiting_prekey_count,
      pairing: %{store: nil}
    }

    {after_count, count_actions} =
      NodeHandler.safe_handle_node(
        %Binary.Node{
          tag: "iq",
          attrs: %{"type" => "result", "id" => "count-1"},
          content: [%Binary.Node{tag: "count", attrs: %{"value" => "10"}, content: nil}]
        },
        state
      )

    assert after_count.prekey_count_query_id == nil
    assert after_count.post_auth_phase == :awaiting_passive_ack
    assert after_count.passive_iq_id == "passive-1"
    assert count_actions == []

    {after_passive, passive_actions} =
      NodeHandler.safe_handle_node(
        %Binary.Node{
          tag: "iq",
          attrs: %{"type" => "result", "id" => "passive-1"},
          content: nil
        },
        after_count
      )

    assert after_passive.passive_iq_id == nil
    assert after_passive.digest_iq_id == nil
    assert after_passive.post_auth_phase == :complete

    assert [
             {:send_node,
              %Binary.Node{
                tag: "ib",
                content: [%Binary.Node{tag: "unified_session", attrs: %{"id" => id}}]
              }},
             :mark_authenticated
           ] = passive_actions

    assert is_binary(id)
  end

  test "post-auth digest stays opt-in" do
    state = %{
      store: ExWapp.Store.Memory.new(initial_data: %{}),
      runtime_cfg: %{protocol: %{post_auth_digest_enabled: true}},
      pending_iqs: %{},
      stats: %{messages_received: 0, errors: 0},
      prekey_count_query_id: nil,
      prekey_upload_iq_id: nil,
      pending_prekey_upload: [],
      passive_iq_id: "passive-1",
      digest_iq_id: nil,
      post_auth_phase: :awaiting_passive_ack,
      pairing: %{store: nil}
    }

    {after_passive, passive_actions} =
      NodeHandler.safe_handle_node(
        %Binary.Node{
          tag: "iq",
          attrs: %{"type" => "result", "id" => "passive-1"},
          content: nil
        },
        state
      )

    assert is_binary(after_passive.digest_iq_id)
    assert after_passive.post_auth_phase == :awaiting_digest

    assert [
             {:send_node,
              %Binary.Node{
                tag: "iq",
                attrs: %{"type" => "get", "xmlns" => "encrypt", "to" => "s.whatsapp.net"},
                content: [%Binary.Node{tag: "digest"}]
              }}
           ] = passive_actions

    digest_id = after_passive.digest_iq_id

    {after_digest, digest_actions} =
      NodeHandler.safe_handle_node(
        %Binary.Node{
          tag: "iq",
          attrs: %{"type" => "result", "id" => digest_id},
          content: [%Binary.Node{tag: "digest", attrs: %{}, content: nil}]
        },
        after_passive
      )

    assert after_digest.digest_iq_id == nil
    assert after_digest.post_auth_phase == :complete

    assert [
             {:send_node,
              %Binary.Node{
                tag: "ib",
                content: [%Binary.Node{tag: "unified_session", attrs: %{"id" => id}}]
              }},
             :mark_authenticated
           ] = digest_actions

    assert is_binary(id)
  end

  test "pair-success action only notifies QR success and does not start unified session" do
    queue =
      start_supervised!({OutboundQueue, session: self(), transport: TestTransport})

    OutboundQueue.set_conn(queue, self())

    NodeHandler.safe_handle_action({:status, :success}, %{
      outbound_queue: queue,
      qr_subscribers: %{},
      runtime_cfg: %{}
    })

    refute_receive {:transport_send, %Binary.Node{tag: "ib"}}, 100
  end

  test "contact-change action broadcasts a typed event and schedules contact sync" do
    session_id = "contacts-#{System.unique_integer([:positive])}"
    :ok = Phoenix.PubSub.subscribe(ExWapp.PubSub, "ex_wapp:session:#{session_id}")

    payload = %{
      from: "105716408963194@lid",
      jids: ["105716408963194@lid"],
      notification_id: "CONTACTS_1",
      timestamp: "1730000300"
    }

    assert :ok =
             NodeHandler.safe_handle_action(
               {:contacts_changed, payload},
               %{session_id: session_id}
             )

    assert_receive {:ex_wapp_session, :contacts_changed, ^payload}
    assert_receive {:app_state_sync_collections, ["critical_unblock_low"]}
  end

  test "placeholder-resend action is forwarded to the session worker" do
    metadata = %{from_me: true}

    assert :ok =
             NodeHandler.safe_handle_action(
               {:request_placeholder_resend, "15550002222@lid", "15550009999:7@s.whatsapp.net",
                "MESSAGE_1", metadata},
               %{}
             )

    assert_receive {:request_placeholder_resend, "15550002222@lid",
                    "15550009999:7@s.whatsapp.net", "MESSAGE_1", ^metadata}
  end

  test "retry and placeholder actions forward the identifiers and metadata to the session" do
    jid = "1555@s.whatsapp.net"

    for action <- [
          {:retry_outgoing_message, jid, "m1"},
          {:retry_outgoing_message, jid, "m2", %{count: 2}}
        ] do
      NodeHandler.safe_handle_action(action, %{})
      assert_receive ^action
    end

    NodeHandler.safe_handle_action({:request_placeholder_resend, jid, jid, "m3"}, %{})
    assert_receive {:request_placeholder_resend, ^jid, ^jid, "m3", %{}}
    ref = make_ref()

    assert :ok =
             NodeHandler.safe_handle_action({:error, :expired}, %{
               qr_subscribers: %{ref => {self(), nil}}
             })

    assert_receive {:ex_wapp_qr, ^ref, {:error, :expired}}
  end

  test "unknown initialization extensions leave the transport open until a stream error" do
    state = %{stats: %{errors: 0}, session_id: nil}

    for children <- [nil, ["extension", %Binary.Node{tag: "future"}]] do
      assert {^state, []} =
               NodeHandler.safe_handle_node(%Binary.Node{tag: "ib", content: children}, state)
    end

    refute_received {:connection_event, _}

    error = %Binary.Node{
      tag: "stream:error",
      attrs: %{"code" => "599"},
      content: [
        %Binary.Node{tag: "extension", content: [%Binary.Node{tag: "child"}]},
        %Binary.Node{tag: "detail", content: "private"},
        "unexpected"
      ]
    }

    assert {^state, []} = NodeHandler.safe_handle_node(error, state)
    assert_receive {:connection_event, {:transport, {:closed, {:stream_error, "599", nil}}}}
  end

  test "a stopped queue or unsupported action does not prevent subsequent auth events" do
    {queue, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^queue, :normal}
    state = %{outbound_queue: queue}
    assert :ok = NodeHandler.safe_handle_action(:restart_stream, state)
    assert :ok = NodeHandler.safe_handle_action({:unsupported, :extension}, state)
    NodeHandler.safe_handle_action(:mark_auth_connected, state)
    assert_receive {:connection_event, {:auth, :success_received}}
  end
end
