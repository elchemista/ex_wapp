defmodule ExWapp.OutboundSessionRefreshTest do
  use ExUnit.Case, async: true

  alias ExWapp.{Binary, Session, Signal}
  alias ExWapp.Message.Handler.Wire.Fields
  alias ExWapp.Session.Account
  alias ExWapp.Session.Worker.Outbound
  alias ExWapp.Signal.{Encryption, SessionStore}
  alias ExWapp.Store.Memory

  defmodule FakeTransport do
    def send_node(conn, node) when is_pid(conn) do
      send(conn, {:transport_send, self(), node})
      :ok
    end

    def restart_stream(_conn), do: :ok
  end

  defmodule SessionSink do
    use GenServer

    def start_link(opts \\ []) do
      GenServer.start_link(__MODULE__, Keyword.get(opts, :initial, nil))
    end

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:update_signal_sessions, sessions}, _from, _state) do
      {:reply, :ok, sessions}
    end
  end

  test "text and peer protocol sends fail while the transport is unavailable" do
    proto = %WAWebProtobufsE2E.Message{conversation: "must not send"}

    for state <- [%{status: :disconnected}, %{status: :connected, conn: nil}] do
      assert {:error, {:not_connected, status}} =
               Outbound.send_text_worker(self(), state, "123@s.whatsapp.net", "text")

      assert status == state.status

      assert {:error, {:not_connected, ^status}} =
               Outbound.send_peer_proto_worker(self(), state, proto)

      assert {:error, {:not_connected, ^status}} =
               Outbound.send_proto_worker(self(), state, "123@s.whatsapp.net", proto)
    end

    refute_received {:transport_send, _, _}
  end

  test "peer protocol sends without a paired account return an explicit error" do
    store = Memory.new()
    on_exit(fn -> Memory.stop(store) end)
    state = %{store: store, conn: self(), status: :connected}

    assert {:error, :missing_local_account_jid} =
             Outbound.send_peer_proto_worker(self(), state, %WAWebProtobufsE2E.Message{})

    refute_received {:transport_send, _, _}
  end

  test "a final batch flush failure does not turn a transmitted message into a failed send" do
    %{store: original, local_signal: local} = build_local_store("11111111111@s.whatsapp.net")
    store = ExWapp.Test.FaultStore.new(initial_data: ExWapp.Store.load!(original))
    recipient = "22222222222@s.whatsapp.net"
    bundle = build_remote_bundle(recipient)
    sessions = build_existing_session(local, recipient, bundle)
    session = start_supervised!({SessionSink, initial: sessions})

    conn =
      start_fake_conn(self(), %{
        device_map: %{recipient => [recipient]},
        prekey_bundles: %{recipient => bundle}
      })

    state = outbound_state(store, conn, sessions)

    ExWapp.Test.FaultStore.arm(store, :finish_batch, {:return, {:error, :disk_full}})
    assert {:ok, id} = Outbound.send_text_worker(session, state, recipient, "sent once")
    assert_receive {:message_send, %Binary.Node{attrs: %{"id" => ^id}}}
    refute_received {:message_send, _}
  end

  test "refresh includes a new recipient device even when it shares our device number" do
    local_jid = "11111111111:91@s.whatsapp.net"
    recipient_base_jid = "22222222222@s.whatsapp.net"
    recipient_linked_jid = "22222222222:91@s.whatsapp.net"

    %{store: store, local_signal: local_signal} = build_local_store(local_jid)
    recipient_base_bundle = build_remote_bundle(recipient_base_jid)
    recipient_linked_bundle = build_remote_bundle(recipient_linked_jid)

    signal_sessions =
      build_existing_session(local_signal, recipient_base_jid, recipient_base_bundle)

    session_pid = start_supervised!({SessionSink, initial: signal_sessions})

    conn =
      start_fake_conn(self(), %{
        device_map: %{
          recipient_base_jid => [recipient_base_jid, recipient_linked_jid]
        },
        prekey_bundles: %{
          recipient_base_jid => recipient_base_bundle,
          recipient_linked_jid => recipient_linked_bundle
        }
      })

    state = outbound_state(store, conn, signal_sessions)

    assert {:ok, _message_id} =
             Outbound.send_text_worker(session_pid, state, recipient_base_jid, "hello")

    assert_receive {:prekey_request, requested_jids}
    assert_received {:usync_query, _}
    refute_received {:usync_query, _}

    assert Enum.sort(requested_jids) ==
             Enum.sort([recipient_base_jid, recipient_linked_jid])

    assert_receive {:message_send, %Binary.Node{tag: "message"} = node}

    assert Enum.sort(encrypted_participant_targets(node)) ==
             Enum.sort([recipient_base_jid, recipient_linked_jid])
  end

  test "healthy single-device recipient reuses the existing session without a prekey refresh" do
    local_jid = "33333333333@s.whatsapp.net"
    recipient_base_jid = "44444444444@s.whatsapp.net"

    %{store: store, local_signal: local_signal} = build_local_store(local_jid)
    recipient_base_bundle = build_remote_bundle(recipient_base_jid)

    signal_sessions =
      build_existing_session(local_signal, recipient_base_jid, recipient_base_bundle)

    session_pid = start_supervised!({SessionSink, initial: signal_sessions})

    conn =
      start_fake_conn(self(), %{
        device_map: %{
          recipient_base_jid => [recipient_base_jid]
        },
        prekey_bundles: %{
          recipient_base_jid => recipient_base_bundle
        }
      })

    state = outbound_state(store, conn, signal_sessions)

    assert {:ok, _message_id} =
             Outbound.send_text_worker(session_pid, state, recipient_base_jid, "hello")

    refute_receive {:prekey_request, _requested_jids}, 50
    assert_receive {:message_send, %Binary.Node{tag: "message"}}
  end

  test "direct media puts every supported mediatype on participant enc nodes" do
    local_jid = "55555555555@s.whatsapp.net"
    recipient_jid = "66666666666@s.whatsapp.net"

    %{store: store, local_signal: local_signal} = build_local_store(local_jid)
    recipient_bundle = build_remote_bundle(recipient_jid)
    signal_sessions = build_existing_session(local_signal, recipient_jid, recipient_bundle)
    session_pid = start_supervised!({SessionSink, initial: signal_sessions})

    conn =
      start_fake_conn(self(), %{
        device_map: %{recipient_jid => [recipient_jid]},
        prekey_bundles: %{recipient_jid => recipient_bundle}
      })

    state = outbound_state(store, conn, signal_sessions)

    for mediatype <- ~w(image ptt document vcard) do
      proto = %WAWebProtobufsE2E.Message{conversation: "#{mediatype} payload"}

      assert {:ok, _message_id} =
               Outbound.send_proto_worker(session_pid, state, recipient_jid, proto,
                 chat_text: "#{mediatype} payload",
                 message_node_type: "media",
                 mediatype: mediatype
               )

      assert_receive {:message_send,
                      %Binary.Node{tag: "message", attrs: attrs, content: content} = node}

      assert attrs["type"] == "media"
      refute Map.has_key?(attrs, "mediatype")

      assert Enum.all?(encrypted_participant_nodes(node), fn %Binary.Node{content: [enc]} ->
               enc.attrs["mediatype"] == mediatype
             end)

      refute Enum.any?(content, &match?(%Binary.Node{tag: "meta"}, &1))
    end
  end

  test "additional message nodes are appended for event metadata" do
    local_jid = "77777777777@s.whatsapp.net"
    recipient_jid = "88888888888@s.whatsapp.net"

    %{store: store, local_signal: local_signal} = build_local_store(local_jid)
    recipient_bundle = build_remote_bundle(recipient_jid)
    signal_sessions = build_existing_session(local_signal, recipient_jid, recipient_bundle)
    session_pid = start_supervised!({SessionSink, initial: signal_sessions})

    conn =
      start_fake_conn(self(), %{
        device_map: %{recipient_jid => [recipient_jid]},
        prekey_bundles: %{recipient_jid => recipient_bundle}
      })

    state = outbound_state(store, conn, signal_sessions)
    proto = %WAWebProtobufsE2E.Message{conversation: "event payload"}
    meta = %Binary.Node{tag: "meta", attrs: %{"event_type" => "creation"}, content: nil}

    assert {:ok, _message_id} =
             Outbound.send_proto_worker(session_pid, state, recipient_jid, proto,
               chat_text: "event payload",
               message_node_type: "event",
               additional_message_nodes: [meta]
             )

    assert_receive {:message_send, %Binary.Node{tag: "message", attrs: attrs, content: content}}

    assert attrs["type"] == "event"
    assert List.last(content) == meta
  end

  test "a phone chat requests prekeys for the mapped Signal devices and keeps its chat key" do
    assert_mapped_fanout(:phone)
  end

  test "a synced LID chat keeps all remote devices and our other device in the same family" do
    assert_mapped_fanout(:lid)
  end

  defp assert_mapped_fanout(family) do
    pn = "15550001111@s.whatsapp.net"
    lid = "70000001111@lid"
    linked = "70000001111:26@lid"
    own_pn = "15550002222@s.whatsapp.net"
    own_lid = "70000002222@lid"
    own_device = "70000002222:13@lid"

    %{store: store} = build_local_store("15550002222:13@s.whatsapp.net", own_device)

    :ok =
      ExWapp.Store.put(store, :lid_mapping, %{
        {:pn_to_lid, pn} => lid,
        {:lid_to_pn, lid} => pn,
        {:pn_to_lid, own_pn} => own_lid,
        {:lid_to_pn, own_lid} => own_pn
      })

    expected = [lid, linked, own_lid]

    participants =
      case family do
        :lid -> expected
        :phone -> [pn, "15550001111:26@s.whatsapp.net", own_pn]
      end

    [destination | _] = participants

    conn =
      start_fake_conn(self(), %{
        device_map: %{lid => [lid, linked], own_lid => [own_lid, own_device]},
        prekey_bundles: Map.new(expected, &{&1, build_remote_bundle(&1)}),
        reject_phone_prekeys: true,
        route_via_session: true
      })

    session = start_connected_session(store, conn, SessionStore.new())
    assert {:ok, id} = Session.send_text(session, destination, "hello")
    assert_receive {:prekey_request, ^expected}
    refute_received {:prekey_request, _}

    assert_receive {:message_send,
                    %Binary.Node{attrs: %{"to" => ^destination, "id" => ^id}} = node}

    assert Enum.sort(encrypted_participant_targets(node)) == Enum.sort(participants)
    assert %{id: ^id} = ExWapp.Store.find_message(store, destination, id)
    refute_received {:message_send, _}
  end

  test "consecutive encrypted DMs keep every unconfirmed recipient device in the fanout" do
    local_pn_device_jid = "19995550101:5@s.whatsapp.net"
    local_lid_device_jid = "19995550202:5@lid"
    local_pn_base_jid = "19995550101@s.whatsapp.net"
    local_pn_linked_jid = "19995550101:91@s.whatsapp.net"
    local_lid_base_jid = "19995550202@lid"
    local_lid_linked_jid = "19995550202:91@lid"

    recipient_base_jid = "19995550404@s.whatsapp.net"
    recipient_linked_jid = "19995550404:45@s.whatsapp.net"

    %{store: store, local_signal: local_signal} =
      build_local_store(local_pn_device_jid, local_lid_device_jid)

    signal_sessions = SessionStore.new()

    target_jids = [
      recipient_base_jid,
      recipient_linked_jid,
      local_pn_base_jid,
      local_pn_linked_jid
    ]

    remote_devices =
      target_jids
      |> Enum.map(fn jid -> {jid, build_remote_device(jid)} end)
      |> Map.new()

    prekey_bundles =
      remote_devices
      |> Enum.map(fn {jid, %{bundle: bundle}} -> {jid, bundle} end)
      |> Map.new()

    conn =
      start_fake_conn(self(), %{
        device_map: %{
          recipient_base_jid => [recipient_base_jid, recipient_linked_jid],
          local_lid_base_jid => [
            local_lid_base_jid,
            local_lid_device_jid,
            local_lid_linked_jid
          ]
        },
        prekey_bundles: prekey_bundles,
        route_via_session: true
      })

    session = start_connected_session(store, conn, signal_sessions)

    assert {:ok, message_id} = Session.send_text(session, recipient_base_jid, "hello md")
    assert is_binary(message_id)

    assert_receive {:message_send, %Binary.Node{tag: "message", attrs: attrs} = node}

    assert attrs["to"] == recipient_base_jid

    participant_targets = encrypted_participant_targets(node)

    assert Enum.sort(participant_targets) == Enum.sort(target_jids)
    refute local_pn_device_jid in participant_targets
    refute local_lid_base_jid in participant_targets
    refute local_lid_device_jid in participant_targets
    refute local_lid_linked_jid in participant_targets

    assert Enum.all?(encrypted_participant_nodes(node), fn %Binary.Node{content: [enc_node]} ->
             enc_node.tag == "enc" and enc_node.attrs["type"] in ["pkmsg", "msg"] and
               match?(
                 %Binary.Raw{data: data} when is_binary(data) and byte_size(data) > 0,
                 enc_node.content
               )
           end)

    first_enc_types = participant_enc_types(node)
    assert first_enc_types[recipient_base_jid] == "pkmsg"
    assert first_enc_types[recipient_linked_jid] == "pkmsg"
    assert first_enc_types[local_pn_base_jid] == "pkmsg"
    assert first_enc_types[local_pn_linked_jid] == "pkmsg"

    assert {:ok, second_message_id} =
             Session.send_text(session, recipient_base_jid, "hello md again")

    assert is_binary(second_message_id)

    assert_receive {:message_send, %Binary.Node{tag: "message"} = second_node}

    assert Enum.sort(encrypted_participant_targets(second_node)) == Enum.sort(target_jids)

    second_enc_types = participant_enc_types(second_node)
    assert second_enc_types[recipient_base_jid] == "pkmsg"
    assert second_enc_types[recipient_linked_jid] == "pkmsg"
    assert second_enc_types[local_pn_base_jid] == "pkmsg"
    assert second_enc_types[local_pn_linked_jid] == "pkmsg"

    decrypted_payloads =
      node
      |> encrypted_participant_nodes()
      |> Enum.map(fn %Binary.Node{attrs: %{"jid" => jid}, content: [enc_node]} ->
        plaintext = decrypt_participant_payload(jid, enc_node, remote_devices)
        {jid, plaintext}
      end)
      |> Map.new()

    for jid <- [recipient_base_jid, recipient_linked_jid] do
      plaintext = Map.fetch!(decrypted_payloads, jid)
      assert :binary.match(plaintext, "hello md") != :nomatch
      refute :binary.match(plaintext, recipient_base_jid) != :nomatch
      refute match?(<<0xFA, 0x01, _::binary>>, plaintext)
    end

    for jid <- [local_pn_base_jid, local_pn_linked_jid] do
      plaintext = Map.fetch!(decrypted_payloads, jid)
      assert <<0xFA, 0x01, _::binary>> = plaintext
      assert :binary.match(plaintext, recipient_base_jid) != :nomatch
      assert :binary.match(plaintext, "hello md") != :nomatch
    end

    assert Enum.any?(node.content, &match?(%Binary.Node{tag: "device-identity"}, &1))
    assert local_signal.device_id == 5
  end

  test "consecutive group sends distribute the sender key to every participant and own device" do
    group_jid = "120363099999999999@g.us"

    local_pn_device_jid = "19995550101:5@s.whatsapp.net"
    local_lid_device_jid = "19995550202:5@lid"
    local_pn_base_jid = "19995550101@s.whatsapp.net"
    local_pn_linked_jid = "19995550101:91@s.whatsapp.net"

    first_participant_base_jid = "19995550303@s.whatsapp.net"
    first_participant_linked_jid = "19995550303:17@s.whatsapp.net"
    second_participant_base_jid = "19995550404@s.whatsapp.net"
    second_participant_linked_jid = "19995550404:45@s.whatsapp.net"

    %{store: store} = build_local_store(local_pn_device_jid, local_lid_device_jid)

    target_jids = [
      first_participant_base_jid,
      first_participant_linked_jid,
      second_participant_base_jid,
      second_participant_linked_jid,
      local_pn_base_jid,
      local_pn_linked_jid
    ]

    remote_devices =
      target_jids
      |> Enum.map(fn jid -> {jid, build_remote_device(jid)} end)
      |> Map.new()

    prekey_bundles =
      remote_devices
      |> Enum.map(fn {jid, %{bundle: bundle}} -> {jid, bundle} end)
      |> Map.new()

    group_participants = [
      first_participant_base_jid,
      second_participant_base_jid,
      local_pn_base_jid
    ]

    conn =
      start_fake_conn(self(), %{
        device_map: %{
          first_participant_base_jid => [
            first_participant_base_jid,
            first_participant_linked_jid
          ],
          second_participant_base_jid => [
            second_participant_base_jid,
            second_participant_linked_jid
          ],
          local_pn_base_jid => [
            local_pn_base_jid,
            local_pn_device_jid,
            local_pn_linked_jid
          ]
        },
        group_info: %{participants: group_participants, addressing_mode: "pn"},
        prekey_bundles: prekey_bundles,
        route_via_session: true
      })

    session = start_connected_session(store, conn, SessionStore.new())

    assert {:ok, first_message_id} = Session.send_text(session, group_jid, "hello group md")
    assert is_binary(first_message_id)

    assert_receive {:group_info_query, ^group_jid}
    assert_receive {:usync_query, queried_jids}
    assert Enum.sort(queried_jids) == Enum.sort(group_participants)

    assert_receive {:prekey_request, requested_jids}
    assert Enum.sort(requested_jids) == Enum.sort(target_jids)

    assert_receive {:message_send, %Binary.Node{tag: "message", attrs: first_attrs} = first_node}

    assert first_attrs["to"] == group_jid
    assert first_attrs["addressing_mode"] == "pn"
    assert is_binary(first_attrs["phash"])
    assert Enum.sort(encrypted_participant_targets(first_node)) == Enum.sort(target_jids)
    refute local_pn_device_jid in encrypted_participant_targets(first_node)

    first_enc_types = participant_enc_types(first_node)
    assert Enum.all?(target_jids, &(first_enc_types[&1] == "pkmsg"))

    assert %Binary.Node{content: %Binary.Raw{data: first_skmsg}} =
             group_sender_key_node(first_node)

    assert byte_size(first_skmsg) > 0

    distribution_payloads =
      first_node
      |> encrypted_participant_nodes()
      |> Map.new(fn %Binary.Node{attrs: %{"jid" => jid}, content: [enc_node]} ->
        {jid, decrypt_participant_payload(jid, enc_node, remote_devices)}
      end)

    for jid <- target_jids do
      plaintext = Map.fetch!(distribution_payloads, jid)
      assert :binary.match(plaintext, group_jid) != :nomatch
      refute :binary.match(plaintext, "hello group md") != :nomatch
    end

    assert Enum.any?(first_node.content, &match?(%Binary.Node{tag: "device-identity"}, &1))

    assert {:ok, second_message_id} =
             Session.send_text(session, group_jid, "hello group md again")

    assert is_binary(second_message_id)

    assert_receive {:group_info_query, ^group_jid}
    assert_receive {:usync_query, second_queried_jids}
    assert Enum.sort(second_queried_jids) == Enum.sort(group_participants)

    assert_receive {:message_send, %Binary.Node{tag: "message"} = second_node}

    assert Enum.sort(encrypted_participant_targets(second_node)) == Enum.sort(target_jids)

    second_enc_types = participant_enc_types(second_node)
    assert Enum.all?(target_jids, &(second_enc_types[&1] == "pkmsg"))

    assert %Binary.Node{content: %Binary.Raw{data: second_skmsg}} =
             group_sender_key_node(second_node)

    assert byte_size(second_skmsg) > 0
  end

  test "self-send fans out to all non-current own devices with own-device payloads" do
    local_pn_device_jid = "19995550101:5@s.whatsapp.net"
    local_lid_device_jid = "19995550202:5@lid"
    local_pn_base_jid = "19995550101@s.whatsapp.net"
    local_pn_linked_jid = "19995550101:91@s.whatsapp.net"
    local_lid_base_jid = "19995550202@lid"
    local_lid_linked_jid = "19995550202:91@lid"

    %{store: store} = build_local_store(local_pn_device_jid, local_lid_device_jid)

    signal_sessions = SessionStore.new()

    target_jids = [
      local_pn_base_jid,
      local_pn_linked_jid
    ]

    remote_devices =
      target_jids
      |> Enum.map(fn jid -> {jid, build_remote_device(jid)} end)
      |> Map.new()

    prekey_bundles =
      remote_devices
      |> Enum.map(fn {jid, %{bundle: bundle}} -> {jid, bundle} end)
      |> Map.new()

    conn =
      start_fake_conn(self(), %{
        device_map: %{
          local_pn_base_jid => [
            local_pn_base_jid,
            local_pn_device_jid,
            local_pn_linked_jid
          ],
          local_lid_base_jid => [
            local_lid_base_jid,
            local_lid_device_jid,
            local_lid_linked_jid
          ]
        },
        prekey_bundles: prekey_bundles,
        route_via_session: true
      })

    session = start_connected_session(store, conn, signal_sessions)

    assert {:ok, message_id} = Session.send_text(session, local_pn_base_jid, "note to self")
    assert is_binary(message_id)

    assert_receive {:message_send, %Binary.Node{tag: "message", attrs: attrs} = node}

    assert attrs["to"] == local_pn_base_jid

    participant_targets = encrypted_participant_targets(node)

    assert Enum.sort(participant_targets) == Enum.sort(target_jids)
    refute local_pn_device_jid in participant_targets
    refute local_lid_base_jid in participant_targets
    refute local_lid_device_jid in participant_targets
    refute local_lid_linked_jid in participant_targets

    decrypted_payloads =
      node
      |> encrypted_participant_nodes()
      |> Enum.map(fn %Binary.Node{attrs: %{"jid" => jid}, content: [enc_node]} ->
        plaintext = decrypt_participant_payload(jid, enc_node, remote_devices)
        {jid, plaintext}
      end)
      |> Map.new()

    for jid <- target_jids do
      plaintext = Map.fetch!(decrypted_payloads, jid)
      assert <<0xFA, 0x01, _::binary>> = plaintext
      assert :binary.match(plaintext, local_pn_base_jid) != :nomatch
      assert :binary.match(plaintext, "note to self") != :nomatch
    end

    assert Enum.any?(node.content, &match?(%Binary.Node{tag: "device-identity"}, &1))
  end

  test "placeholder recovery sends an encrypted peer-data request to the primary device" do
    local_pn_device_jid = "19995550101:5@s.whatsapp.net"
    local_lid_device_jid = "19995550202:5@lid"
    local_pn_base_jid = "19995550101@s.whatsapp.net"
    local_lid_base_jid = "19995550202@lid"
    chat_jid = "19995550404@s.whatsapp.net"

    %{store: store, local_signal: local_signal, local_bundle: local_bundle} =
      build_local_store(local_pn_device_jid, local_lid_device_jid)

    primary_device = build_remote_device(local_pn_base_jid)

    {signal_sessions, primary_sessions} =
      establish_inbound_session(
        local_pn_device_jid,
        local_pn_base_jid,
        local_signal,
        local_bundle,
        primary_device.signal
      )

    conn =
      start_fake_conn(self(), %{
        device_map: %{
          local_pn_base_jid => [local_pn_base_jid, local_pn_device_jid],
          local_lid_base_jid => [local_lid_base_jid, local_lid_device_jid]
        },
        prekey_bundles: %{local_pn_base_jid => primary_device.bundle},
        route_via_session: true
      })

    session = start_connected_session(store, conn, signal_sessions)

    send(
      session,
      {:request_placeholder_resend, chat_jid, local_pn_device_jid, "UNAVAILABLE_1",
       %{from_me: true}}
    )

    assert_receive {:message_send,
                    %Binary.Node{tag: "message", attrs: attrs, content: content} = node},
                   1_000

    assert attrs == %{
             "category" => "peer",
             "id" => attrs["id"],
             "to" => local_pn_base_jid,
             "type" => "text"
           }

    assert is_binary(attrs["id"])
    assert Enum.any?(content, &match?(%Binary.Node{tag: "meta"}, &1))
    refute Enum.any?(content, &match?(%Binary.Node{tag: "participants"}, &1))

    encrypted_node = Enum.find(content, &match?(%Binary.Node{tag: "enc"}, &1))
    assert %Binary.Node{} = encrypted_node
    assert encrypted_node.attrs["type"] == "msg"

    plaintext =
      decrypt_direct_payload(
        local_pn_device_jid,
        encrypted_node,
        primary_device.signal,
        primary_sessions
      )

    assert {:ok, message_fields} = Fields.decode_safe(plaintext)
    protocol_message = Fields.first_length_delimited(message_fields, 12)
    assert {:ok, protocol_fields} = Fields.decode_safe(protocol_message)
    assert Fields.first_varint(protocol_fields, 2) == 16

    request = Fields.first_length_delimited(protocol_fields, 16)
    assert {:ok, request_fields} = Fields.decode_safe(request)
    assert Fields.first_varint(request_fields, 1) == 4

    [resend_request] = Fields.all_length_delimited(request_fields, 5)
    assert {:ok, resend_fields} = Fields.decode_safe(resend_request)
    message_key = Fields.first_length_delimited(resend_fields, 1)
    assert {:ok, key_fields} = Fields.decode_safe(message_key)
    assert Fields.first_length_delimited(key_fields, 1) == chat_jid
    assert Fields.first_varint(key_fields, 2) == 1
    assert Fields.first_length_delimited(key_fields, 3) == "UNAVAILABLE_1"
    assert Fields.first_length_delimited(key_fields, 4) == nil

    refute Enum.any?(node.content, &match?(%Binary.Node{tag: "device-identity"}, &1))
    refute_receive {:prekey_request, _requested_jids}, 50
  end

  test "public history request reaches the primary device encrypted with its priority and anchor" do
    local_pn_device_jid = "19995550101:5@s.whatsapp.net"
    local_lid_device_jid = "19995550202:5@lid"
    local_pn_base_jid = "19995550101@s.whatsapp.net"
    local_lid_base_jid = "19995550202@lid"
    chat_jid = "19995550404@s.whatsapp.net"

    %{store: store, local_signal: local_signal, local_bundle: local_bundle} =
      build_local_store(local_pn_device_jid, local_lid_device_jid)

    primary_device = build_remote_device(local_pn_base_jid)

    {signal_sessions, primary_sessions} =
      establish_inbound_session(
        local_pn_device_jid,
        local_pn_base_jid,
        local_signal,
        local_bundle,
        primary_device.signal
      )

    conn =
      start_fake_conn(self(), %{
        device_map: %{
          local_pn_base_jid => [local_pn_base_jid, local_pn_device_jid],
          local_lid_base_jid => [local_lid_base_jid, local_lid_device_jid]
        },
        prekey_bundles: %{local_pn_base_jid => primary_device.bundle},
        route_via_session: true
      })

    session = start_connected_session(store, conn, signal_sessions)

    anchor = %{id: "OLDEST", from_me: false, timestamp: 1_800_000_000}
    assert {:ok, request_id} = ExWapp.request_history(session, chat_jid, anchor, count: 25)
    assert_receive {:message_send, %Binary.Node{attrs: attrs, content: content}}, 1_000
    assert attrs["id"] == request_id
    assert attrs["to"] == local_pn_base_jid
    assert attrs["category"] == "peer"
    assert attrs["push_priority"] == "high_force"
    assert attrs["privacy_sensitive"] == "1"
    refute Enum.any?(content, &match?(%Binary.Node{tag: "participants"}, &1))
    enc = Enum.find(content, &match?(%Binary.Node{tag: "enc"}, &1))

    plaintext =
      decrypt_direct_payload(local_pn_device_jid, enc, primary_device.signal, primary_sessions)

    proto = WAWebProtobufsE2E.Message.decode!(plaintext)
    request = proto.protocolMessage.peerDataOperationRequestMessage
    assert request.peerDataOperationRequestType == :HISTORY_SYNC_ON_DEMAND
    assert request.historySyncOnDemandRequest.chatJID == chat_jid
    assert request.historySyncOnDemandRequest.oldestMsgID == "OLDEST"
    assert request.historySyncOnDemandRequest.oldestMsgFromMe == false
    assert request.historySyncOnDemandRequest.oldestMsgTimestampMS == 1_800_000_000
    assert request.historySyncOnDemandRequest.onDemandMsgCount == 25
    assert ExWapp.Chat.messages(store, chat_jid) == []
  end

  test "send_text_worker returns not_connected when the runtime is disconnected" do
    assert {:error, {:not_connected, :disconnected}} =
             Outbound.send_text_worker(
               self(),
               %{status: :disconnected, conn: nil},
               "15550001111@s.whatsapp.net",
               "hello"
             )
  end

  defp outbound_state(store, conn, signal_sessions) do
    %{
      conn: conn,
      runtime_cfg: %{
        iq: %{
          default_timeout_ms: 500,
          prekey_timeout_ms: 500,
          usync_timeout_ms: 500
        }
      },
      session_id: "test-session",
      signal_sessions: signal_sessions,
      store: store,
      status: :connected,
      transport_mod: FakeTransport
    }
  end

  defp start_connected_session(store, conn, signal_sessions, opts \\ []) do
    session =
      start_supervised!(
        {Session,
         [
           store: store,
           transport: FakeTransport,
           max_concurrency: Keyword.get(opts, :max_concurrency, 32),
           runtime: %{
             throttle: %{enabled: false},
             iq: %{
               default_timeout_ms: 500,
               prekey_timeout_ms: 500,
               usync_timeout_ms: Keyword.get(opts, :iq_timeout, 500)
             }
           }
         ]}
      )

    :sys.replace_state(session, fn state ->
      %{
        state
        | conn: conn,
          signal_sessions: signal_sessions,
          status: :connected,
          transport_ready?: true
      }
    end)

    session
  end

  defp build_local_store(local_jid) do
    build_local_store(local_jid, nil)
  end

  defp build_local_store(local_jid, local_lid) do
    {:ok, signal_info, local_signal} = Signal.bootstrap(%{device_attrs: %{"jid" => local_jid}})

    client_info =
      %{jid: local_jid}
      |> maybe_put_lid(local_lid)

    pairing_device =
      %{jid: local_jid}
      |> maybe_put_lid(local_lid)

    store =
      Memory.new(
        initial_data: %{
          client_info: client_info,
          pairing: %{adv_device_identity: <<1, 2, 3, 4>>, device: pairing_device},
          signal: local_signal
        }
      )

    %{store: store, local_signal: local_signal, local_bundle: signal_info.bundle}
  end

  defp maybe_put_lid(map, nil), do: map
  defp maybe_put_lid(map, lid), do: Map.put(map, :lid, lid)

  defp build_remote_bundle(jid) do
    %{bundle: bundle} = build_remote_device(jid)
    bundle
  end

  defp build_remote_device(jid) do
    {:ok, signal_info, signal_state} = Signal.bootstrap(%{device_attrs: %{"jid" => jid}})

    %{
      bundle: signal_info.bundle,
      signal: signal_state
    }
  end

  defp decrypt_participant_payload(
         jid,
         %Binary.Node{attrs: attrs, content: %Binary.Raw{data: ciphertext}},
         remote_devices
       ) do
    %{signal: signal_state} = Map.fetch!(remote_devices, jid)
    enc_type = Map.get(attrs, "type", "msg")

    is_prekey? = enc_type == "pkmsg"

    {:ok, padded_plaintext, _sessions} =
      SessionStore.decrypt_message(
        SessionStore.new(),
        "19995550101:5@s.whatsapp.net",
        ciphertext,
        is_prekey?,
        signal_state.identity_key,
        %{
          signed_prekeys: signal_state.signed_prekeys,
          prekeys: signal_state.prekeys
        }
      )

    Encryption.unpad_message(padded_plaintext)
  end

  defp decrypt_participant_payload(_jid, _node, _remote_devices) do
    flunk("participant node did not contain encrypted raw payload")
  end

  defp decrypt_direct_payload(
         sender_jid,
         %Binary.Node{attrs: attrs, content: %Binary.Raw{data: ciphertext}},
         remote_signal,
         remote_sessions
       ) do
    enc_type = Map.get(attrs, "type", "msg")

    {:ok, padded_plaintext, _sessions} =
      SessionStore.decrypt_message(
        remote_sessions,
        sender_jid,
        ciphertext,
        enc_type == "pkmsg",
        remote_signal.identity_key,
        %{
          signed_prekeys: remote_signal.signed_prekeys,
          prekeys: remote_signal.prekeys
        }
      )

    Encryption.unpad_message(padded_plaintext)
  end

  defp establish_inbound_session(
         local_device_jid,
         primary_device_jid,
         local_signal,
         local_bundle,
         primary_signal
       ) do
    {:ok, ciphertext, :prekey, primary_sessions} =
      SessionStore.encrypt_message(
        SessionStore.new(),
        local_device_jid,
        Encryption.pad_message("session continuity seed"),
        primary_signal.identity_key,
        primary_signal.registration_id,
        local_bundle
      )

    {:ok, _plaintext, local_sessions} =
      SessionStore.decrypt_message(
        SessionStore.new(),
        primary_device_jid,
        ciphertext,
        true,
        local_signal.identity_key,
        %{
          signed_prekeys: local_signal.signed_prekeys,
          prekeys: local_signal.prekeys
        }
      )

    {local_sessions, primary_sessions}
  end

  defp encrypted_participant_targets(%Binary.Node{} = node) do
    node
    |> encrypted_participant_nodes()
    |> Enum.map(fn %Binary.Node{attrs: attrs} -> Map.fetch!(attrs, "jid") end)
  end

  defp encrypted_participant_nodes(%Binary.Node{content: content}) when is_list(content) do
    content
    |> Enum.find(fn
      %Binary.Node{tag: "participants"} -> true
      _ -> false
    end)
    |> case do
      %Binary.Node{content: participants} when is_list(participants) -> participants
      _ -> []
    end
  end

  defp encrypted_participant_nodes(_node), do: []

  defp participant_enc_types(node) do
    node
    |> encrypted_participant_nodes()
    |> Map.new(fn %Binary.Node{attrs: %{"jid" => jid}, content: [enc_node]} ->
      {jid, enc_node.attrs["type"]}
    end)
  end

  defp group_sender_key_node(%Binary.Node{content: content}) when is_list(content) do
    Enum.find(content, fn
      %Binary.Node{tag: "enc", attrs: %{"type" => "skmsg"}} -> true
      _ -> false
    end)
  end

  defp group_sender_key_node(_node), do: nil

  defp build_existing_session(local_signal, recipient_jid, recipient_bundle) do
    {:ok, _session, _base_key, signal_sessions} =
      SessionStore.get_or_create_session(
        SessionStore.new(),
        recipient_jid,
        local_signal.identity_key,
        recipient_bundle,
        local_signal.registration_id,
        force: true
      )

    signal_sessions
  end

  defp start_fake_conn(owner, responses) do
    spawn_link(fn -> fake_conn_loop(owner, responses) end)
  end

  defp fake_conn_loop(owner, responses) do
    receive do
      {:transport_send, caller,
       %Binary.Node{
         tag: "iq",
         attrs: %{"xmlns" => "w:g2", "id" => id, "to" => group_jid}
       }} ->
        send(owner, {:group_info_query, group_jid})

        response = build_group_info_response(id, Map.fetch!(responses, :group_info))
        deliver_iq_response(caller, id, response, responses)
        fake_conn_loop(owner, responses)

      {:transport_send, caller,
       %Binary.Node{tag: "iq", attrs: %{"xmlns" => "usync", "id" => id}} = node} ->
        send(owner, {:usync_query, extract_query_jids(node)})
        deliver_iq_response(caller, id, build_usync_response(id, responses.device_map), responses)
        fake_conn_loop(owner, responses)

      {:transport_send, caller,
       %Binary.Node{tag: "iq", attrs: %{"xmlns" => "encrypt", "id" => id}} = node} ->
        requested_jids = extract_query_jids(node)
        send(owner, {:prekey_request, requested_jids})

        response =
          if Map.get(responses, :reject_phone_prekeys, false) and
               Enum.any?(requested_jids, &String.ends_with?(&1, "@s.whatsapp.net")) do
            %Binary.Node{
              tag: "iq",
              attrs: %{"id" => id, "type" => "error"},
              content: [
                %Binary.Node{tag: "error", attrs: %{"code" => "400", "text" => "bad-request"}}
              ]
            }
          else
            build_prekey_response(id, responses.prekey_bundles, requested_jids)
          end

        deliver_iq_response(caller, id, response, responses)

        fake_conn_loop(owner, responses)

      {:transport_send, _caller, %Binary.Node{tag: "message"} = node} ->
        send(owner, {:message_send, node})
        fake_conn_loop(owner, responses)
    end
  end

  defp deliver_iq_response(caller, _id, response, %{route_via_session: true}) do
    send(caller, {:inbound_node, response})
  end

  defp deliver_iq_response(caller, id, response, _responses) do
    send(caller, {:prekey_response, id, response})
  end

  defp extract_query_jids(%Binary.Node{content: content}) when is_list(content) do
    content
    |> extract_users()
    |> Enum.map(fn %Binary.Node{attrs: attrs} -> Map.fetch!(attrs, "jid") end)
  end

  defp extract_query_jids(_node), do: []

  defp extract_users(content) when is_list(content) do
    Enum.flat_map(content, fn
      %Binary.Node{tag: "usync", content: usync_content} ->
        usync_content
        |> Enum.find(fn
          %Binary.Node{tag: "list"} -> true
          _ -> false
        end)
        |> case do
          %Binary.Node{content: users} when is_list(users) -> users
          _ -> []
        end

      %Binary.Node{tag: "key", content: users} when is_list(users) ->
        users

      _ ->
        []
    end)
  end

  defp build_usync_response(id, device_map) do
    %Binary.Node{
      tag: "iq",
      attrs: %{"id" => id, "type" => "result"},
      content: [
        %Binary.Node{
          tag: "usync",
          attrs: %{},
          content: [
            %Binary.Node{
              tag: "list",
              attrs: %{},
              content: Enum.map(device_map, &build_usync_user_node/1)
            }
          ]
        }
      ]
    }
  end

  defp build_group_info_response(id, group_info) do
    group_attrs =
      case Map.get(group_info, :addressing_mode) do
        mode when mode in ["lid", "pn"] -> %{"addressing_mode" => mode}
        _ -> %{}
      end

    %Binary.Node{
      tag: "iq",
      attrs: %{"id" => id, "type" => "result"},
      content: [
        %Binary.Node{
          tag: "group",
          attrs: group_attrs,
          content:
            Enum.map(Map.fetch!(group_info, :participants), fn participant_jid ->
              %Binary.Node{
                tag: "participant",
                attrs: %{"jid" => participant_jid},
                content: nil
              }
            end)
        }
      ]
    }
  end

  defp build_usync_user_node({base_jid, device_jids}) do
    user =
      base_jid
      |> String.split("@", parts: 2)
      |> hd()

    %Binary.Node{
      tag: "user",
      attrs: %{"jid" => base_jid},
      content: [
        %Binary.Node{
          tag: "devices",
          attrs: %{},
          content: [
            %Binary.Node{
              tag: "device-list",
              attrs: %{},
              content:
                Enum.map(device_jids, fn device_jid ->
                  device_id =
                    case device_jid
                         |> String.split("@", parts: 2)
                         |> hd()
                         |> String.split(":", parts: 2) do
                      [^user] -> "0"
                      [^user, id] -> id
                      _ -> "0"
                    end

                  %Binary.Node{tag: "device", attrs: %{"id" => device_id}, content: nil}
                end)
            }
          ]
        }
      ]
    }
  end

  defp build_prekey_response(id, prekey_bundles, requested_jids) do
    %Binary.Node{
      tag: "iq",
      attrs: %{"id" => id, "type" => "result"},
      content: [
        %Binary.Node{
          tag: "list",
          attrs: %{},
          content:
            Enum.map(requested_jids, fn jid ->
              build_prekey_user_node(jid, Map.fetch!(prekey_bundles, jid))
            end)
        }
      ]
    }
  end

  defp build_prekey_user_node(jid, bundle) do
    registration_id = Map.fetch!(bundle, :registration_id)
    identity_key = Map.fetch!(bundle, :identity_key)
    signed_prekey = Map.fetch!(bundle, :signed_prekey)
    prekey = Map.fetch!(bundle, :prekey)

    %Binary.Node{
      tag: "user",
      attrs: %{"jid" => jid},
      content: [
        %Binary.Node{
          tag: "registration",
          attrs: %{},
          content: Binary.raw(<<registration_id::big-32>>)
        },
        %Binary.Node{
          tag: "identity",
          attrs: %{},
          content: Binary.raw(identity_key)
        },
        Account.signed_prekey_to_node(signed_prekey),
        Account.prekey_to_node(prekey.id, prekey.public)
      ]
    }
  end

  test "two in-flight sends share a session while a third receives immediate backpressure" do
    %{store: store} = build_local_store("19995550101:5@s.whatsapp.net")

    session =
      start_connected_session(store, self(), SessionStore.new(),
        max_concurrency: 2,
        iq_timeout: 15_000
      )

    first = Task.async(fn -> Session.send_text(session, "100@s.whatsapp.net", "first") end)
    assert_receive {:transport_send, ^session, %Binary.Node{tag: "iq"}}, 3_000
    second = Task.async(fn -> Session.send_text(session, "200@s.whatsapp.net", "second") end)
    assert_receive {:transport_send, ^session, %Binary.Node{tag: "iq"}}, 3_000

    assert {:error, :send_workers_busy} =
             Session.send_text(session, "300@s.whatsapp.net", "third")

    assert ^store = GenServer.call(session, :get_store)
    operations = :sys.get_state(session).send_coordinator.operations
    assert map_size(operations) == 2
    Enum.each(Map.keys(operations), &Process.exit(&1, :kill))
    assert {:error, {:send_worker_exited, :killed}} = Task.await(first)
    assert {:error, {:send_worker_exited, :killed}} = Task.await(second)
    assert :sys.get_state(session).send_coordinator.operations == %{}
  end

  test "interactive operations use the supervised encrypted session transport" do
    peer = "19995550303@s.whatsapp.net"
    %{store: store} = build_local_store("19995550101:5@s.whatsapp.net")
    remote = build_remote_device(peer)

    conn =
      start_fake_conn(self(), %{
        device_map: %{peer => [peer]},
        prekey_bundles: %{peer => remote.bundle},
        route_via_session: true
      })

    session = start_connected_session(store, conn, SessionStore.new())

    assert {:ok, "P"} = ExWapp.send_poll(session, peer, "When?", ["Mon", "Tue"], id: "P")
    assert_receive {:message_send, %Binary.Node{attrs: %{"type" => "poll", "id" => "P"}} = node}
    assert %Binary.Node{attrs: %{"polltype" => "creation"}} = List.last(node.content)
    [%Binary.Node{content: [enc]}] = encrypted_participant_nodes(node)

    proto =
      peer
      |> decrypt_participant_payload(enc, %{peer => remote})
      |> WAWebProtobufsE2E.Message.decode!()

    assert proto.pollCreationMessage.name == "When?"
    assert Enum.map(proto.pollCreationMessage.options, & &1.optionName) == ["Mon", "Tue"]

    assert ExWapp.Chat.find_message(store, peer, "P").raw.details.secret ==
             proto.messageContextInfo.messageSecret

    assert {:ok, "V"} = ExWapp.send_poll_vote(session, peer, "P", ["Tue"], id: "V")
    assert_receive {:message_send, %Binary.Node{attrs: %{"type" => "poll", "id" => "V"}} = vote}
    assert %Binary.Node{attrs: %{"polltype" => "vote"}} = List.last(vote.content)
    assert {:ok, "E"} = ExWapp.edit_message(session, peer, "original", "edit", id: "E")
    assert_receive {:message_send, %Binary.Node{attrs: %{"id" => "E", "edit" => "1"}}}
    assert {:ok, "R"} = ExWapp.revoke_message(session, peer, "original", id: "R")
    assert_receive {:message_send, %Binary.Node{attrs: %{"id" => "R", "edit" => "7"}}}
  end

  test "recovery resends cached text and protobufs with their original IDs over the session transport" do
    local = "15550000111:3@s.whatsapp.net"
    peer = "15550000222@s.whatsapp.net"
    %{store: store} = build_local_store(local)

    conn =
      start_fake_conn(self(), %{
        device_map: %{peer => [peer]},
        prekey_bundles: %{peer => build_remote_bundle(peer)},
        route_via_session: true
      })

    session = start_connected_session(store, conn, SessionStore.new())

    cached = %{
      "retry-text" => %{jid: peer, text: "hello"},
      "retry-proto" => %{jid: peer, proto: ExWapp.Messages.build_text_proto("again"), opts: []}
    }

    :sys.replace_state(session, fn state ->
      state
      |> Map.put(:outgoing_retry_payloads, cached)
      |> put_in([Access.key!(:runtime_cfg), :send, :retry_backoff_ms], [1])
    end)

    send(session, {:retry_outgoing_message, peer, "retry-text"})

    assert_receive {:message_send, %Binary.Node{attrs: %{"id" => "retry-text", "to" => ^peer}}},
                   2_000

    send(session, {:retry_outgoing_message, peer, "retry-proto", %{recipient: peer}})

    assert_receive {:message_send, %Binary.Node{attrs: %{"id" => "retry-proto", "to" => ^peer}}},
                   2_000

    assert ExWapp.Chat.messages(store, peer) == []
  end
end
