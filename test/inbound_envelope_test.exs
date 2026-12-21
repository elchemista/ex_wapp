defmodule ExWapp.Message.Handler.Inbound.EnvelopeTest do
  use ExUnit.Case, async: true

  alias ExWapp.Message.Handler.Inbound.Envelope
  alias ExWapp.Signal.SessionStore
  alias ExWapp.Store
  alias ExWapp.Store.Memory

  test "learns the LID when a direct sender or group participant uses a phone number" do
    phone = "15550001111:16@s.whatsapp.net"
    pn = "15550001111@s.whatsapp.net"
    lid = "90000000001@lid"
    group = "120363000000000000@g.us"

    for {from, participant, attrs} <- [
          {phone, nil, %{"sender_lid" => lid}},
          {group, phone, %{"participant_lid" => lid}}
        ] do
      store = Memory.new()
      on_exit(fn -> Memory.stop(store) end)
      Envelope.persist_lid_mappings(%{store: store}, attrs, from, participant)
      mapping = Store.get(store, :lid_mapping, %{})
      assert mapping[{:pn_to_lid, pn}] == lid
      assert mapping[{:lid_to_pn, lid}] == pn
      refute Map.has_key?(mapping, {:pn_to_lid, group})
    end
  end

  test "does not infer a device from a stale reverse mapping or map a group as a phone" do
    group = "120363000000000000@g.us"
    pn = "15550001111@s.whatsapp.net"
    lid = "90000000001@lid"
    mapping = %{{:lid_to_pn, lid} => pn, {:pn_to_lid, pn} => "90000000002@lid"}
    store = Memory.new(initial_data: %{lid_mapping: mapping})
    on_exit(fn -> Memory.stop(store) end)
    state = %{store: store}

    Envelope.persist_lid_mappings(state, %{"sender_lid" => lid}, group, nil)
    assert Store.get(store, :lid_mapping) == mapping

    context = Envelope.decrypt_context(%{}, state, group, "90000000001:16@lid", %{})
    refute "15550001111:16@s.whatsapp.net" in context.sender_candidates
  end

  test "orders local payloads first and synthesizes cross-family sender devices" do
    local_jid = "15550009999@s.whatsapp.net"
    pn_sender = "15550001111@s.whatsapp.net"
    lid_device = "90000000001:5@lid"

    non_matching_payload = %{
      ciphertext: <<1>>,
      to_jid: "15550008888@s.whatsapp.net"
    }

    matching_payload = %{
      ciphertext: <<2>>,
      to_jid: local_jid
    }

    context =
      Envelope.decrypt_context(
        %{enc_candidates: [non_matching_payload, matching_payload]},
        %{store: nil, signal_sessions: SessionStore.new()},
        pn_sender,
        lid_device,
        %{"sender_pn" => pn_sender, "to" => local_jid}
      )

    assert context.decryptable_payloads == [matching_payload, non_matching_payload]
    assert lid_device in context.sender_candidates
    assert "15550001111:5@s.whatsapp.net" in context.sender_candidates
  end

  test "persists PN and LID pairs observed on the envelope" do
    store = Memory.new()

    state = %{store: store}
    lid = "90000000001@lid"
    pn = "15550001111@s.whatsapp.net"

    assert Envelope.persist_lid_mappings(
             state,
             %{"sender_lid" => lid, "sender_pn" => pn},
             lid,
             nil
           ) == state

    data = Store.load!(store)

    assert data.lid_mapping[{:pn_to_lid, pn}] == lid
    assert data.lid_mapping[{:lid_to_pn, lid}] == pn
  end

  test "honors explicit from_me envelope values" do
    assert Envelope.from_me?(
             %{"from_me" => "1"},
             "15550001111@s.whatsapp.net",
             %{store: nil},
             %{}
           )
  end

  test "uses participant_pn for a group LID sender without an addressing_mode hint" do
    store = Memory.new()
    on_exit(fn -> Memory.stop(store) end)
    state = %{store: store, signal_sessions: SessionStore.new()}
    group = "120363000000000000@g.us"
    lid = "90000000001:5@lid"
    pn = "15550001111@s.whatsapp.net"
    attrs = %{"participant_pn" => pn}

    assert Envelope.persist_lid_mappings(state, attrs, group, lid) == state
    mapping = Store.load!(store).lid_mapping
    assert mapping[{:lid_to_pn, "90000000001@lid"}] == pn

    context = Envelope.decrypt_context(%{ciphertext: <<1>>}, state, group, lid, attrs)
    assert pn in context.sender_candidates
    assert "15550001111:5@s.whatsapp.net" in context.sender_candidates
  end

  test "authorizes self-only protocol senders from PN, LID, and group participant" do
    own_pn = "15550009999@s.whatsapp.net"
    own_lid = "90000000099@lid"
    own_device = "15550009999:7@s.whatsapp.net"
    other = "15550001111@s.whatsapp.net"

    store =
      Memory.new(
        initial_data: %{
          pairing: %{device: %{jid: own_pn}},
          client_info: %{jid: own_pn, lid: own_lid}
        }
      )

    state = %{store: store}
    direct_attrs = %{"to" => own_pn}

    assert Envelope.own_sender?(direct_attrs, own_pn, nil, state)
    assert Envelope.own_sender?(direct_attrs, own_device, nil, state)
    assert Envelope.own_sender?(%{"to" => own_lid}, own_lid, nil, state)

    group_attrs = %{"to" => own_pn, "from" => "12000000000@g.us"}
    assert Envelope.own_sender?(group_attrs, "12000000000@g.us", own_pn, state)

    refute Envelope.own_sender?(direct_attrs, other, nil, state)
    refute Envelope.own_sender?(group_attrs, "12000000000@g.us", other, state)

    refute Envelope.own_sender?(
             %{"to" => own_pn, "recipient" => other},
             other,
             nil,
             state
           )

    refute Envelope.own_sender?(%{"to" => other}, other, nil, %{store: nil})
    refute Envelope.own_sender?(direct_attrs, "invalid", nil, state)
  end

  test "invalid envelopes cannot authorize a sender or record a device" do
    state = %{store: Memory.new()}
    refute Envelope.from_me?(nil, "1555@s.whatsapp.net", state, %{})
    refute Envelope.own_sender?(nil, "1555@s.whatsapp.net", nil, state)
    assert Envelope.persist_lid_mappings(state, nil, nil, nil) == state
    assert Envelope.persist_observed_devices(state, nil, nil, nil) == :ok
    pn = "1555@s.whatsapp.net"
    lid = "90001@lid"
    Envelope.persist_lid_mappings(state, %{"sender_pn" => "1666@s.whatsapp.net"}, pn, nil)
    assert Store.get(state.store, :lid_mapping, %{}) == %{}
    Envelope.persist_lid_mappings(state, %{"sender_pn" => lid}, pn, nil)
    assert Store.get(state.store, :lid_mapping)[{:pn_to_lid, pn}] == lid
  end

  test "a failed alias write is isolated and can be replayed" do
    store = ExWapp.Test.FaultStore.new()
    state = %{store: store}
    pn = "1555@s.whatsapp.net"
    lid = "7000@lid"
    attrs = %{"sender_lid" => lid, "sender_pn" => pn}
    ExWapp.Test.FaultStore.arm(store, :update, :raise)
    assert ^state = Envelope.persist_lid_mappings(state, attrs, lid, nil)
    assert Store.get(store, :lid_mapping, %{}) == %{}
    assert ^state = Envelope.persist_lid_mappings(state, attrs, lid, nil)
    assert Store.get(store, :lid_mapping)[{:pn_to_lid, pn}] == lid
  end
end
