defmodule ExWapp.Message.Handler.Inbound.DecryptorTest do
  use ExUnit.Case, async: true

  alias ExWapp.Message.Handler.Inbound.Decryptor
  alias ExWapp.Signal.SessionStore
  alias ExWapp.Store.Memory

  test "group messages retain the device number when only the stored PN/LID mapping is available" do
    alias ExWapp.Signal.{Encryption, SenderKey}
    group = "120363043214477337@g.us"
    pn = "15550001111@s.whatsapp.net"
    lid = "90000000001@lid"
    device = "15550001111:16@s.whatsapp.net"
    mapping = %{{:pn_to_lid, pn} => lid, {:lid_to_pn, lid} => pn}
    sender = Memory.new()
    receiver = Memory.new(initial_data: %{lid_mapping: mapping})

    on_exit(fn ->
      Memory.stop(sender)
      Memory.stop(receiver)
    end)

    assert {:ok, dist} = SenderKey.create_outbound_distribution_message(sender, group, device)

    assert {:ok, 1} =
             SenderKey.process_distributions_from_plaintext(receiver, group, device, dist)

    padded = Encryption.pad_message("example")
    assert {:ok, cipher} = SenderKey.encrypt_outbound_group_message(sender, group, device, padded)

    state = %{store: receiver, signal_sessions: SessionStore.new()}
    data = %{ciphertext: cipher, encrypted: true, enc_type: "skmsg", enc_version: "2"}

    assert {:ok, %{plaintext: "example", sender_jid: ^device}, _} =
             Decryptor.decrypt(data, state, group, "90000000001:16@lid", %{})
  end

  test "normalizes an encrypted message when the store is missing" do
    message_data = %{
      encrypted: true,
      enc_type: "msg",
      enc_candidates: [%{enc_type: "msg", ciphertext: <<1>>, to_jid: nil}]
    }

    state = %{store: nil, signal_sessions: SessionStore.new()}

    assert {:error, updated_message_data, ^state} =
             Decryptor.decrypt(
               message_data,
               state,
               "15550001111@s.whatsapp.net",
               nil,
               %{}
             )

    assert updated_message_data.decrypt_status == {:error, :missing_store}
  end

  test "reports missing sender candidates before attempting Signal decrypt" do
    store = Memory.new()

    message_data = %{
      encrypted: true,
      enc_type: "msg",
      enc_candidates: [%{enc_type: "msg", ciphertext: <<1>>, to_jid: nil}]
    }

    state = %{store: store, signal_sessions: SessionStore.new()}

    assert {:error, updated_message_data, ^state} =
             Decryptor.decrypt(message_data, state, "", nil, %{})

    assert updated_message_data.decrypt_status == {:error, :no_sender_candidates}
  end

  test "reports missing ciphertext candidates before attempting Signal decrypt" do
    store = Memory.new()

    message_data = %{
      encrypted: true,
      enc_type: "msg",
      enc_candidates: [%{enc_type: "msg", ciphertext: nil, to_jid: nil}]
    }

    state = %{store: store, signal_sessions: SessionStore.new()}

    assert {:error, updated_message_data, ^state} =
             Decryptor.decrypt(
               message_data,
               state,
               "15550001111@s.whatsapp.net",
               nil,
               %{}
             )

    assert updated_message_data.decrypt_status == {:error, :no_ciphertext_candidates}
  end
end
