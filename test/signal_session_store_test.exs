defmodule ExWapp.SignalSessionStoreTest do
  use ExUnit.Case, async: true

  alias ExWapp.Signal.{Keys, SessionStore, WireFormat}

  test "serializes concurrent ETS encryptions for one recipient" do
    local_identity = Keys.generate_key_pair()
    remote = remote_device(5_001, 201, 231)
    jid = "15550003001:7@s.whatsapp.net"
    message_count = 64

    store = SessionStore.new_ets()

    assert {:ok, _session, _base_key, ^store} =
             SessionStore.get_or_create_session(
               store,
               jid,
               local_identity,
               remote.bundle,
               3_001
             )

    results =
      1..message_count
      |> Enum.map(fn index ->
        fn ->
          SessionStore.encrypt_message(
            store,
            jid,
            "concurrent-#{index}",
            local_identity,
            3_001,
            %{}
          )
        end
      end)
      |> run_concurrently()

    counters =
      Enum.map(results, fn {:ok, ciphertext, type, ^store} ->
        signal_message_counter(ciphertext, type)
      end)

    assert Enum.sort(counters) == Enum.to_list(0..(message_count - 1))
    assert {:ok, session} = SessionStore.get_session(store, jid)
    assert session.sending_chain.counter == message_count
  end

  test "serializes concurrent ETS send and receive ratchet mutations" do
    alice_identity = Keys.generate_key_pair()
    bob = remote_device(5_002, 202, 232)
    alice_jid = "15550003002:3@s.whatsapp.net"
    bob_jid = "15550003003:9@s.whatsapp.net"
    alice_store = SessionStore.new_ets()
    bob_store = SessionStore.new_ets()

    assert {:ok, opening, :prekey, ^alice_store} =
             SessionStore.encrypt_message(
               alice_store,
               bob_jid,
               "opening",
               alice_identity,
               3_002,
               bob.bundle
             )

    assert {:ok, "opening", ^bob_store} =
             SessionStore.decrypt_message(
               bob_store,
               alice_jid,
               opening,
               true,
               bob.identity,
               bob.local_prekeys
             )

    assert {:ok, acknowledgement, :whisper, ^bob_store} =
             SessionStore.encrypt_message(
               bob_store,
               alice_jid,
               "acknowledgement",
               bob.identity,
               4_002,
               %{}
             )

    assert {:ok, "acknowledgement", ^alice_store} =
             SessionStore.decrypt_message(
               alice_store,
               bob_jid,
               acknowledgement,
               false,
               alice_identity,
               empty_prekeys()
             )

    Enum.each(1..24, fn round ->
      expected_inbound = "inbound-#{round}"
      expected_outbound = "outbound-#{round}"

      assert {:ok, inbound, :whisper, ^bob_store} =
               SessionStore.encrypt_message(
                 bob_store,
                 alice_jid,
                 expected_inbound,
                 bob.identity,
                 4_002,
                 %{}
               )

      assert {:ok, before_session} = SessionStore.get_session(alice_store, bob_jid)
      before_sending_counter = before_session.sending_chain.counter
      before_receiving_counter = before_session.receiving_chain.counter
      before_remote_ratchet_key = before_session.remote_ratchet_key
      assert {:ok, inbound_message} = WireFormat.parse_signal_message(inbound)

      [send_result, receive_result] =
        run_concurrently([
          fn ->
            SessionStore.encrypt_message(
              alice_store,
              bob_jid,
              expected_outbound,
              alice_identity,
              3_002,
              %{}
            )
          end,
          fn ->
            SessionStore.decrypt_message(
              alice_store,
              bob_jid,
              inbound,
              false,
              alice_identity,
              empty_prekeys()
            )
          end
        ])

      assert {:ok, outbound, :whisper, ^alice_store} = send_result
      assert {:ok, ^expected_inbound, ^alice_store} = receive_result

      assert {:ok, after_session} = SessionStore.get_session(alice_store, bob_jid)

      if inbound_message.ratchet_key == before_remote_ratchet_key do
        assert after_session.sending_chain.counter == before_sending_counter + 1
        assert after_session.receiving_chain.counter == before_receiving_counter + 1
      else
        assert after_session.remote_ratchet_key == inbound_message.ratchet_key
        assert after_session.receiving_chain.counter == inbound_message.counter + 1

        assert (after_session.sending_chain.counter == 0 and
                  after_session.previous_counter == before_sending_counter + 1) or
                 (after_session.sending_chain.counter == 1 and
                    after_session.previous_counter == before_sending_counter)
      end

      assert {:ok, ^expected_outbound, ^bob_store} =
               SessionStore.decrypt_message(
                 bob_store,
                 alice_jid,
                 outbound,
                 false,
                 bob.identity,
                 bob.local_prekeys
               )
    end)
  end

  test "encrypt_message wraps as prekey when base_key is provided for an already-created session" do
    local_identity = Keys.generate_key_pair()
    remote_identity = Keys.generate_key_pair()

    signed_id = 51
    prekey_id = 77

    signed_prekey = Keys.generate_signed_prekey(remote_identity, signed_id)
    one_time_prekey = Keys.generate_prekey(prekey_id)

    bundle = %{
      registration_id: 1234,
      identity_key: remote_identity.public,
      signed_prekey: %{
        id: signed_id,
        public: signed_prekey.public,
        signature: signed_prekey.signature
      },
      prekey: %{id: prekey_id, public: one_time_prekey.public}
    }

    jid = "111222333@s.whatsapp.net"

    {:ok, _session, base_key, store_after_create} =
      SessionStore.get_or_create_session(SessionStore.new(), jid, local_identity, bundle, 99)

    assert is_binary(base_key)
    assert byte_size(base_key) == 32

    {:ok, _ciphertext, type, _store_after_encrypt} =
      SessionStore.encrypt_message(
        store_after_create,
        jid,
        "hello",
        local_identity,
        99,
        Map.put(bundle, :base_key, base_key)
      )

    assert type == :prekey
  end

  test "get_or_create_session with force recreates an existing session and returns a new base key" do
    local_identity = Keys.generate_key_pair()
    remote_identity = Keys.generate_key_pair()

    signed_id = 52
    prekey_id = 78

    signed_prekey = Keys.generate_signed_prekey(remote_identity, signed_id)
    one_time_prekey = Keys.generate_prekey(prekey_id)

    bundle = %{
      registration_id: 1235,
      identity_key: remote_identity.public,
      signed_prekey: %{
        id: signed_id,
        public: signed_prekey.public,
        signature: signed_prekey.signature
      },
      prekey: %{id: prekey_id, public: one_time_prekey.public}
    }

    jid = "111222334@s.whatsapp.net"

    {:ok, first_session, first_base_key, store_after_first} =
      SessionStore.get_or_create_session(SessionStore.new(), jid, local_identity, bundle, 99)

    assert is_binary(first_base_key)

    {:ok, reused_session, nil, _store_after_reuse} =
      SessionStore.get_or_create_session(store_after_first, jid, local_identity, bundle, 99)

    assert reused_session == first_session

    {:ok, forced_session, forced_base_key, _store_after_force} =
      SessionStore.get_or_create_session(
        store_after_first,
        jid,
        local_identity,
        bundle,
        99,
        force: true
      )

    assert is_binary(forced_base_key)
    assert byte_size(forced_base_key) == 32
    refute forced_session == first_session
    refute forced_base_key == first_base_key
  end

  test "outbound prekey remains pending even after the recipient decrypts it" do
    alice_identity = Keys.generate_key_pair()
    bob_identity = Keys.generate_key_pair()

    signed_id = 90
    prekey_id = 120

    bob_signed_prekey = Keys.generate_signed_prekey(bob_identity, signed_id)
    bob_one_time_prekey = Keys.generate_prekey(prekey_id)

    bob_bundle = %{
      registration_id: 4321,
      identity_key: bob_identity.public,
      signed_prekey: %{
        id: signed_id,
        public: bob_signed_prekey.public,
        signature: bob_signed_prekey.signature
      },
      prekey: %{id: prekey_id, public: bob_one_time_prekey.public}
    }

    alice_store0 = SessionStore.new()
    bob_store0 = SessionStore.new()

    bob_jid = "999888777@s.whatsapp.net"
    alice_jid = "444555666@s.whatsapp.net"

    {:ok, first_ciphertext, :prekey, alice_store1} =
      SessionStore.encrypt_message(
        alice_store0,
        bob_jid,
        "first",
        alice_identity,
        1001,
        bob_bundle
      )

    bob_local_prekeys = %{
      signed_prekeys: %{signed_id => bob_signed_prekey},
      prekeys: %{prekey_id => bob_one_time_prekey}
    }

    {:ok, "first", bob_store1} =
      SessionStore.decrypt_message(
        bob_store0,
        alice_jid,
        first_ciphertext,
        true,
        bob_identity,
        bob_local_prekeys
      )

    {:ok, second_ciphertext, :prekey, _alice_store2} =
      SessionStore.encrypt_message(alice_store1, bob_jid, "second", alice_identity, 1001, %{})

    {:ok, "second", _bob_store2} =
      SessionStore.decrypt_message(
        bob_store1,
        alice_jid,
        second_ciphertext,
        true,
        bob_identity,
        bob_local_prekeys
      )
  end

  test "stores sessions per device JID without collapsing device suffixes" do
    store =
      SessionStore.new()
      |> SessionStore.put_session("111222333:1@s.whatsapp.net", %{id: 1})
      |> SessionStore.put_session("111222333:2@s.whatsapp.net", %{id: 2})

    assert SessionStore.has_session?(store, "111222333:1@s.whatsapp.net")
    assert SessionStore.has_session?(store, "111222333:2@s.whatsapp.net")
    refute SessionStore.has_session?(store, "111222333:3@s.whatsapp.net")

    assert {:ok, %{id: 1}} = SessionStore.get_session(store, "111222333:1@s.whatsapp.net")
    assert {:ok, %{id: 2}} = SessionStore.get_session(store, "111222333:2@s.whatsapp.net")
  end

  test "replace accepts an ETS-backed snapshot source" do
    source =
      SessionStore.new_ets()
      |> SessionStore.put_session("111222333:1@s.whatsapp.net", %{id: 1})

    map_target = SessionStore.replace(SessionStore.new(), source)
    ref_target = SessionStore.replace(SessionStore.new_ets(), source)

    assert SessionStore.snapshot(map_target) == SessionStore.snapshot(source)
    assert SessionStore.snapshot(ref_target) == SessionStore.snapshot(source)
  end

  test "repeated prekey wrappers reuse existing session and keep reply decryptable" do
    alice_identity = Keys.generate_key_pair()
    bob_identity = Keys.generate_key_pair()

    signed_id = 91
    prekey_id = 121

    bob_signed_prekey = Keys.generate_signed_prekey(bob_identity, signed_id)
    bob_one_time_prekey = Keys.generate_prekey(prekey_id)

    bob_bundle = %{
      registration_id: 4322,
      identity_key: bob_identity.public,
      signed_prekey: %{
        id: signed_id,
        public: bob_signed_prekey.public,
        signature: bob_signed_prekey.signature
      },
      prekey: %{id: prekey_id, public: bob_one_time_prekey.public}
    }

    alice_jid = "444555667@s.whatsapp.net"
    bob_jid = "999888778@s.whatsapp.net"

    bob_local_prekeys = %{
      signed_prekeys: %{signed_id => bob_signed_prekey},
      prekeys: %{prekey_id => bob_one_time_prekey}
    }

    {:ok, _alice_session, base_key, alice_store0} =
      SessionStore.get_or_create_session(
        SessionStore.new(),
        bob_jid,
        alice_identity,
        bob_bundle,
        1002
      )

    assert is_binary(base_key)

    {:ok, first_ciphertext, :prekey, alice_store1} =
      SessionStore.encrypt_message(
        alice_store0,
        bob_jid,
        "first-prekey",
        alice_identity,
        1002,
        %{}
      )

    {:ok, second_ciphertext, :prekey, alice_store2} =
      SessionStore.encrypt_message(
        alice_store1,
        bob_jid,
        "second-prekey",
        alice_identity,
        1002,
        %{}
      )

    {:ok, third_ciphertext, :prekey, alice_store3} =
      SessionStore.encrypt_message(
        alice_store2,
        bob_jid,
        "third-prekey",
        alice_identity,
        1002,
        %{}
      )

    {:ok, "first-prekey", bob_store1} =
      SessionStore.decrypt_message(
        SessionStore.new(),
        alice_jid,
        first_ciphertext,
        true,
        bob_identity,
        bob_local_prekeys
      )

    {:ok, "second-prekey", bob_store2} =
      SessionStore.decrypt_message(
        bob_store1,
        alice_jid,
        second_ciphertext,
        true,
        bob_identity,
        bob_local_prekeys
      )

    {:ok, "third-prekey", bob_store3} =
      SessionStore.decrypt_message(
        bob_store2,
        alice_jid,
        third_ciphertext,
        true,
        bob_identity,
        bob_local_prekeys
      )

    {:ok, reply_ciphertext, :whisper, bob_store4} =
      SessionStore.encrypt_message(
        bob_store3,
        alice_jid,
        "reply-whisper",
        bob_identity,
        2003,
        %{}
      )

    {:ok, "reply-whisper", alice_store4} =
      SessionStore.decrypt_message(
        alice_store3,
        bob_jid,
        reply_ciphertext,
        false,
        alice_identity,
        %{signed_prekeys: %{}, prekeys: %{}}
      )

    assert SessionStore.get_pending_prekey(alice_store4, bob_jid) == :not_found

    {:ok, followup_ciphertext, :whisper, _alice_store5} =
      SessionStore.encrypt_message(
        alice_store4,
        bob_jid,
        "after-reply",
        alice_identity,
        1002,
        %{}
      )

    {:ok, "after-reply", _bob_store5} =
      SessionStore.decrypt_message(
        bob_store4,
        alice_jid,
        followup_ciphertext,
        false,
        bob_identity,
        bob_local_prekeys
      )
  end

  test "a retained session that decrypts a peer message is promoted back to current" do
    alice_identity = Keys.generate_key_pair()
    bob = remote_device(4_503, 93, 123)
    alice_jid = "444555669:32@lid"
    bob_jid = "999888780:7@lid"

    alice_signed_prekey = Keys.generate_signed_prekey(alice_identity, 94)
    alice_one_time_prekey = Keys.generate_prekey(124)

    alice_bundle = %{
      registration_id: 4_504,
      identity_key: alice_identity.public,
      signed_prekey: %{
        id: 94,
        public: alice_signed_prekey.public,
        signature: alice_signed_prekey.signature
      },
      prekey: %{id: 124, public: alice_one_time_prekey.public}
    }

    assert {:ok, first_ciphertext, :prekey, alice_store1} =
             SessionStore.encrypt_message(
               SessionStore.new(),
               bob_jid,
               "first",
               alice_identity,
               4_505,
               bob.bundle
             )

    assert {:ok, second_ciphertext, :prekey, _alice_store2} =
             SessionStore.encrypt_message(
               alice_store1,
               bob_jid,
               "second",
               alice_identity,
               4_505,
               %{}
             )

    assert {:ok, "first", bob_store1} =
             SessionStore.decrypt_message(
               SessionStore.new(),
               alice_jid,
               first_ciphertext,
               true,
               bob.identity,
               bob.local_prekeys
             )

    assert {:ok, first_envelope} = WireFormat.parse_prekey_signal_message(first_ciphertext)
    assert {:ok, first_receiving_session} = SessionStore.get_session(bob_store1, alice_jid)
    assert first_receiving_session.initiator_base_key == first_envelope.base_key

    assert {:ok, refreshed_session, _base_key, bob_store2} =
             SessionStore.get_or_create_session(
               bob_store1,
               alice_jid,
               bob.identity,
               alice_bundle,
               4_503,
               force: true
             )

    assert length(refreshed_session.previous_sessions) == 1

    consumed_prekeys = %{bob.local_prekeys | prekeys: %{}}

    assert {:ok, "second", bob_store3} =
             SessionStore.decrypt_message(
               bob_store2,
               alice_jid,
               second_ciphertext,
               true,
               bob.identity,
               consumed_prekeys
             )

    # The peer is demonstrably still on the session that decrypted this message,
    # so it becomes the session Bob encrypts with; the forced outbound refresh is
    # demoted in its place. Leaving the refresh as current would send every reply
    # on a session the peer has moved off, which the server rejects with 463.
    assert {:ok, current_session} = SessionStore.get_session(bob_store3, alice_jid)
    assert current_session.initiator_base_key == first_envelope.base_key
    refute current_session.initiator_base_key == refreshed_session.initiator_base_key
    assert length(current_session.previous_sessions) == 1

    assert [demoted] = current_session.previous_sessions
    assert demoted.initiator_base_key == refreshed_session.initiator_base_key

    assert {:error, :message_key_not_found} =
             SessionStore.decrypt_message(
               bob_store3,
               alice_jid,
               second_ciphertext,
               true,
               bob.identity,
               consumed_prekeys
             )
  end

  test "pending prekey state is independent for every recipient device" do
    alice_identity = Keys.generate_key_pair()
    alice_jid = "444555668:5@s.whatsapp.net"
    device_one_jid = "999888779@s.whatsapp.net"
    device_one_lid_alias = "777666555@lid"
    device_two_jid = "999888779:23@s.whatsapp.net"

    device_one = remote_device(4_401, 101, 131)
    device_two = remote_device(4_402, 102, 132)

    {:ok, device_one_ciphertext, :prekey, alice_store1} =
      SessionStore.encrypt_message(
        SessionStore.new(),
        device_one_jid,
        "to-device-one",
        alice_identity,
        1003,
        device_one.bundle
      )

    {:ok, _device_two_ciphertext, :prekey, alice_store2} =
      SessionStore.encrypt_message(
        alice_store1,
        device_two_jid,
        "to-device-two",
        alice_identity,
        1003,
        device_two.bundle
      )

    alice_store2 =
      SessionStore.copy_session(alice_store2, device_one_jid, device_one_lid_alias)

    {:ok, "to-device-one", device_one_store1} =
      SessionStore.decrypt_message(
        SessionStore.new(),
        alice_jid,
        device_one_ciphertext,
        true,
        device_one.identity,
        device_one.local_prekeys
      )

    {:ok, reply_ciphertext, :whisper, device_one_store2} =
      SessionStore.encrypt_message(
        device_one_store1,
        alice_jid,
        "device-one-reply",
        device_one.identity,
        2004,
        %{}
      )

    {:ok, "device-one-reply", alice_store3} =
      SessionStore.decrypt_message(
        alice_store2,
        device_one_lid_alias,
        reply_ciphertext,
        false,
        alice_identity,
        %{signed_prekeys: %{}, prekeys: %{}}
      )

    assert SessionStore.get_pending_prekey(alice_store3, device_one_jid) == :not_found
    assert SessionStore.get_pending_prekey(alice_store3, device_one_lid_alias) == :not_found
    assert {:ok, _pending} = SessionStore.get_pending_prekey(alice_store3, device_two_jid)

    assert SessionStore.get_session(alice_store3, device_one_jid) ==
             SessionStore.get_session(alice_store3, device_one_lid_alias)

    assert {:ok, _ciphertext, :whisper, _alice_store4} =
             SessionStore.encrypt_message(
               alice_store3,
               device_one_jid,
               "confirmed-device",
               alice_identity,
               1003,
               %{}
             )

    assert {:ok, _ciphertext, :prekey, _alice_store4} =
             SessionStore.encrypt_message(
               alice_store3,
               device_two_jid,
               "still-pending-device",
               alice_identity,
               1003,
               %{}
             )

    assert SessionStore.has_session?(device_one_store2, alice_jid)
  end

  test "pending prekeys persist through ETS snapshots and PN/LID aliases" do
    source_jid = "15550001111:7@lid"
    alias_jid = "15550002222:7@s.whatsapp.net"
    pending = %{base_key: :binary.copy(<<7>>, 32), prekey_id: 77, signed_prekey_id: 9}

    map_store =
      SessionStore.new()
      |> SessionStore.put_session(source_jid, %{initiator_base_key: pending.base_key})
      |> SessionStore.put_pending_prekey(source_jid, pending)
      |> SessionStore.copy_session(source_jid, alias_jid)

    assert {:ok, ^pending} = SessionStore.get_pending_prekey(map_store, source_jid)
    assert {:ok, ^pending} = SessionStore.get_pending_prekey(map_store, alias_jid)

    ets_store = SessionStore.new_ets(map_store)
    assert SessionStore.snapshot(ets_store) == SessionStore.snapshot(map_store)

    assert ets_store
           |> SessionStore.delete_session(alias_jid)
           |> SessionStore.get_pending_prekey(alias_jid) == :not_found

    assert map_store
           |> SessionStore.delete_session(alias_jid)
           |> SessionStore.get_pending_prekey(alias_jid) == :not_found
  end

  defp remote_device(registration_id, signed_id, prekey_id) do
    identity = Keys.generate_key_pair()
    signed_prekey = Keys.generate_signed_prekey(identity, signed_id)
    one_time_prekey = Keys.generate_prekey(prekey_id)

    %{
      identity: identity,
      bundle: %{
        registration_id: registration_id,
        identity_key: identity.public,
        signed_prekey: %{
          id: signed_id,
          public: signed_prekey.public,
          signature: signed_prekey.signature
        },
        prekey: %{id: prekey_id, public: one_time_prekey.public}
      },
      local_prekeys: %{
        signed_prekeys: %{signed_id => signed_prekey},
        prekeys: %{prekey_id => one_time_prekey}
      }
    }
  end

  defp signal_message_counter(ciphertext, :prekey) do
    {:ok, prekey_message} = WireFormat.parse_prekey_signal_message(ciphertext)
    signal_message_counter(prekey_message.message, :whisper)
  end

  defp signal_message_counter(ciphertext, :whisper) do
    {:ok, signal_message} = WireFormat.parse_signal_message(ciphertext)
    signal_message.counter
  end

  defp empty_prekeys, do: %{signed_prekeys: %{}, prekeys: %{}}

  defp run_concurrently(functions) do
    owner = self()
    gate = make_ref()

    tasks =
      Enum.map(functions, fn fun ->
        Task.async(fn ->
          send(owner, {:concurrency_test_ready, gate, self()})

          receive do
            {:concurrency_test_go, ^gate} -> fun.()
          end
        end)
      end)

    task_pids =
      Enum.map(tasks, fn _task ->
        receive do
          {:concurrency_test_ready, ^gate, task_pid} -> task_pid
        end
      end)

    Enum.each(task_pids, &send(&1, {:concurrency_test_go, gate}))
    Task.await_many(tasks, 30_000)
  end

  test "map and ETS sessions resolve structured addresses and expire missing timestamps" do
    peer = "1555:4@s.whatsapp.net"

    for store <- [SessionStore.new(), SessionStore.new_ets()] do
      assert SessionStore.stale_or_missing?(store, [peer], 60_000)
      saved = SessionStore.put_session(store, peer, %{label: :device})

      assert SessionStore.get_session(saved, %{user: "1555", server: "s.whatsapp.net", device: 4}) ==
               {:ok, %{label: :device}}

      refute SessionStore.stale_or_missing?(saved, [peer], 60_000)
      saved = SessionStore.put_session(saved, "1555@s.whatsapp.net", %{label: :base})

      for address <- [%{user: "1555"}, %{user: "1555", server: "s.whatsapp.net"}] do
        assert SessionStore.get_session(saved, address) == {:ok, %{label: :base}}
      end

      assert SessionStore.delete_sessions_for_user(saved, "") == saved

      assert [] ==
               saved
               |> SessionStore.delete_sessions_for_user(peer)
               |> SessionStore.list_sessions()
    end
  end
end
