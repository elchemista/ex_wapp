defmodule ExWapp.ValueBoundariesTest do
  use ExUnit.Case, async: true

  alias ExWapp.Client.Transport.Noop
  alias ExWapp.Domains.Media.Source
  alias ExWapp.Noise.HandshakeSecrets
  alias ExWapp.{Client, Error, Event, Media, Message}

  test "structured errors retain context and render with or without a phase" do
    error =
      Error.new(:send_message, :store, :disk_full,
        message_id: "message-1",
        trace_id: "trace-1",
        metadata: %{retryable: true}
      )

    assert error.message_id == "message-1"
    assert error.trace_id == "trace-1"
    assert error.metadata == %{retryable: true}
    assert Exception.message(error) == "ex_wapp send_message store failed: :disk_full"

    assert "ex_wapp connect failed: :timeout" ==
             :connect |> Error.new(nil, :timeout) |> Exception.message()
  end

  test "events accept an explicit clock value and application metadata" do
    at = ~U[2026-08-26 10:00:00Z]

    assert %Event{
             type: :status,
             payload: :connected,
             session_id: "account-1",
             at: ^at,
             metadata: %{source: :test}
           } =
             Event.new(:status, :connected,
               session_id: "account-1",
               at: at,
               metadata: %{source: :test}
             )

    assert %DateTime{} = Event.new(:status, :connected).at
  end

  test "handshake secrets normalize binary-compatible values" do
    attrs = %{
      write_key: "write",
      read_key: ~c"read",
      handshake_hash: "hash",
      handshake_salt: "salt",
      server_static: "static",
      server_certificate: "certificate"
    }

    assert %HandshakeSecrets{read_key: "read", write_key: "write"} =
             HandshakeSecrets.new(attrs)

    assert %HandshakeSecrets{} = HandshakeSecrets.new(Map.to_list(attrs))
  end

  test "handshake secrets reject missing and incompatible fields" do
    valid = [
      write_key: "write",
      read_key: "read",
      handshake_hash: "hash",
      handshake_salt: "salt",
      server_static: "static",
      server_certificate: "certificate"
    ]

    assert_raise KeyError, fn -> HandshakeSecrets.new(Keyword.delete(valid, :read_key)) end

    assert_raise ArgumentError, ~r/expected binary-compatible/, fn ->
      HandshakeSecrets.new(Keyword.put(valid, :write_key, 123))
    end
  end

  @tag :tmp_dir
  test "media sources distinguish bytes, paths, and already uploaded data", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "payload.bin")
    File.write!(path, "from-file")

    assert {:ok, "inline"} = Source.read({:bytes, "inline"})
    assert {:ok, "from-file"} = Source.read({:path, path})
    assert {:error, :already_uploaded} = Source.read(%Media.Upload{})
    assert {:error, {:unsupported_media_source, :invalid}} = Source.read(:invalid)
  end

  test "the default client transport rejects network operations explicitly" do
    client = %Client{}
    message = Message.text("15550001111@s.whatsapp.net", "hello")

    assert {:error, :missing_transport} = Noop.connect(client)
    assert {:error, :missing_transport} = Noop.send_message(client, message)
  end

  test "contact cards escape delimiters and normalize international phone numbers" do
    alias ExWapp.Contact
    card = Contact.vcard("Ada, A;B\nC", " +39 123 ")

    assert String.split(card, "\r\n") == [
             "BEGIN:VCARD",
             "VERSION:3.0",
             "FN:Ada\\, A\\;B\\nC",
             "TEL;TYPE=CELL;TYPE=VOICE;waid=39123:+39 123",
             "END:VCARD"
           ]

    store = ExWapp.Store.Memory.new()
    :ok = Contact.put(store, "+123", %Contact{jid: "123", full_name: "Ada"})
    assert %{full_name: "Ada", phone_number: "123"} = Contact.get(store, 123)
    assert :ok = Contact.merge_from_sync(store, 123, nil)
    alias ExWapp.Domains.Contacts.JID, as: ContactJID
    assert ContactJID.normalize(123) == "123@s.whatsapp.net"
    assert ContactJID.normalize("123@LID") == "123@lid"
    assert ContactJID.extract_phone("@lid") == nil
  end

  test "stored agent-qualified and hosted JIDs retain their address components" do
    alias ExWapp.JID

    for {agent, device, suffix} <- [{7, 0, ".7"}, {7, 42, ".7:42"}] do
      assert to_string(%JID{user: "123", raw_agent: agent, device: device}) ==
               "123#{suffix}@s.whatsapp.net"
    end

    assert to_string(%JID{user: "123", server: "hosted", raw_agent: 129}) == "123@hosted.lid"
    assert JID.broadcast?(JID.new("status", JID.broadcast_server()))
    assert JID.group?(JID.new("123", JID.group_server()))
    assert JID.user?("123@s.whatsapp.net")
    assert to_string(JID.empty?()) == "s.whatsapp.net"
  end

  test "mixed-key paths handle persisted string keys without creating atoms" do
    alias ExWapp.MapPath
    unknown = "unregistered-#{System.unique_integer([:positive])}"
    data = %{"layer" => %{unknown => %{1 => "value"}}, layer2: nil}
    assert MapPath.get(data, [:layer, unknown, 1]) == "value"
    assert MapPath.first(data, [[:layer2, :name], ["layer", unknown, 1]]) == "value"
    assert MapPath.first(data, :invalid) == nil
    assert MapPath.get(data, nil) == nil
    assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end
  end

  test "acknowledgement codes retain retry decisions for throttled, missing and transient routes" do
    alias ExWapp.Error.Ack

    for {code, category, retry?} <- [
          {"429", :throttled, true},
          {"503", :transient, true},
          {"515", :transient, true},
          {"404", :permanent, false},
          {"405", :permanent, false}
        ] do
      result = Ack.classify(code)
      assert result.category == category
      assert Ack.retriable?(result) == retry?
    end
  end

  test "wire attributes support wrapped bytes and missing optional identity or timestamps" do
    alias ExWapp.Message.Handler.Common

    for bytes <- [{:raw, <<0, 255>>}, [{:raw, <<0, 255>>}], [<<0, 255>>]] do
      assert Common.normalize_content(bytes) == <<0, 255>>
    end

    assert Common.find_child_node(nil, "message") == nil
    assert Common.normalize_jid(:invalid) == ""
    assert Common.normalize_jid_with_device(:invalid) == ""

    assert Common.extract_group_subject([
             %ExWapp.Binary.Node{tag: "subject", attrs: %{"subject" => "Group"}}
           ]) == "Group"

    assert_in_delta Common.parse_timestamp("unknown"), System.system_time(:second), 1
  end

  test "account helpers use empty identities until a store is attached" do
    alias ExWapp.Session.Account
    jid = "1555@s.whatsapp.net"
    assert Account.local_account_device_id(nil) == 0
    assert Account.local_account_chatstate_jid(nil, jid) == ""
    assert Account.local_account_sender_key_jid(nil) == ""
    assert Account.local_account_sender_identity_for_destination(nil, jid) == ""
    assert Account.maybe_append_tctoken([], "123@g.us", nil) == []
  end
end
