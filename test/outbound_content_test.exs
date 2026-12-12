defmodule ExWapp.Session.Outbound.ContentTest do
  use ExUnit.Case, async: true

  alias ExWapp.{Media, Message}
  alias ExWapp.Session.Outbound.Content

  test "prepares location, contact, and event payloads with explicit wire metadata" do
    jid = "15550001111@s.whatsapp.net"

    location = Message.location(jid, 45.46, 9.19, name: "Milan")
    assert {:ok, _proto, location_opts} = Content.prepare(self(), %{}, location)
    assert location_opts[:message_node_type] == "text"
    assert location_opts[:chat_text] == "Milan"
    assert location_opts[:outgoing_raw].content_type == :location

    contact = Message.contact(jid, "Alice", "BEGIN:VCARD\nFN:Alice\nEND:VCARD")
    assert {:ok, _proto, contact_opts} = Content.prepare(self(), %{}, contact)
    assert contact_opts[:message_node_type] == "media"
    assert contact_opts[:mediatype] == "vcard"
    assert contact_opts[:outgoing_raw].contact == contact.body

    event = Message.event(jid, "Meeting", 1_700_000_000, description: "Planning")
    assert {:ok, _proto, event_opts} = Content.prepare(self(), %{}, event)
    assert event_opts[:message_node_type] == "event"
    assert event_opts[:outgoing_raw].event.name == "Meeting"

    assert [%ExWapp.Binary.Node{tag: "meta", attrs: %{"event_type" => "creation"}}] =
             event_opts[:additional_message_nodes]
  end

  test "rejects invalid structured content before the Signal send pipeline" do
    jid = "15550001111@s.whatsapp.net"

    invalid_location = %Message{to: jid, type: :location, body: %{latitude: 91, longitude: 9}}
    invalid_contact = %Message{to: jid, type: :contact, body: %{display_name: "", vcard: ""}}
    invalid_event = %Message{to: jid, type: :event, body: %{name: "", start_time: nil}}

    assert {:error, :invalid_location} = Content.prepare(self(), %{}, invalid_location)
    assert {:error, :invalid_contact} = Content.prepare(self(), %{}, invalid_contact)
    assert {:error, :invalid_event} = Content.prepare(self(), %{}, invalid_event)
  end

  test "accepts matching uploads and rejects media type mismatches" do
    jid = "15550001111@s.whatsapp.net"
    upload = upload(:image)

    assert {:ok, _proto, send_opts} =
             Content.prepare(self(), %{}, Message.image(jid, upload, caption: "hello"))

    assert send_opts[:mediatype] == "image"
    assert send_opts[:chat_text] == "hello"
    assert send_opts[:outgoing_raw].media.type == :image

    assert {:error, {:media_type_mismatch, :audio, :image}} =
             Content.prepare(self(), %{}, Message.audio(jid, upload))
  end

  test "invalid video and sticker options fail before reading a source or uploading" do
    jid = "15550001111@s.whatsapp.net"

    for {type, opts, key} <- [
          {:video, [seconds: -1], :seconds},
          {:video, [gif_playback: "true"], :gif_playback},
          {:sticker, [animated: 1], :animated},
          {:video, [width: 4_294_967_296], :width}
        ] do
      message = %Message{to: jid, type: type, body: {:path, "/never-read-this-file"}, opts: opts}
      assert {:error, {:invalid_media_option, ^key}} = Content.prepare(self(), %{}, message)
    end
  end

  test "history rejects local synthetic anchors and preserves caller identity" do
    anchor = %{id: "history-sync-local", from_me: true, timestamp: 1_700_000_000}

    message =
      Message.history_request("15550001111@s.whatsapp.net", anchor,
        id: "request",
        metadata: %{caller: "test"}
      )

    assert message.id == "request"
    assert message.metadata == %{caller: "test"}
    refute Keyword.has_key?(message.opts, :metadata)
    assert {:error, :invalid_history_anchor} = Content.prepare(self(), %{}, message)
  end

  test "reaction keys use the base JID and accept an empty removal" do
    proto = ExWapp.Messages.build_reaction_proto("15550001111:7@s.whatsapp.net", "original", "")
    assert proto.reactionMessage.key.remoteJID == "15550001111@s.whatsapp.net"
    assert proto.reactionMessage.text == ""
  end

  defp upload(type) do
    %Media.Upload{
      type: type,
      url: "https://example.test/media",
      direct_path: "/mms/#{type}/abc",
      media_key: :binary.copy(<<1>>, 32),
      file_sha256: :binary.copy(<<2>>, 32),
      file_enc_sha256: :binary.copy(<<3>>, 32),
      file_length: 123
    }
  end

  test "malformed command bodies are rejected before preparation or transport" do
    for type <- [:event, :location, :contact, :history_request] do
      message = %Message{to: "1555@s.whatsapp.net", type: type, body: nil}
      assert {:error, {:invalid_content, ^type}} = Content.validate(message)
      assert {:error, {:invalid_content, ^type}} = Content.prepare(self(), %{}, message)
    end

    assert {:error, {:invalid_content, :unknown}} = Content.send(self(), %{}, :unknown)
    assert {:error, {:invalid_content, :unknown}} = Content.prepare(self(), %{}, :unknown)
  end

  test "default constructors retain the destination and select the corresponding wire message" do
    alias ExWapp.Messages
    jid = "1555@s.whatsapp.net"

    for {type, make} <- [
          image: &Message.image/2,
          video: &Message.video/2,
          sticker: &Message.sticker/2,
          document: &Message.document/2
        ] do
      source = upload(type)

      assert %Message{type: ^type, to: ^jid, body: ^source, opts: [], metadata: %{}} =
               make.(jid, source)
    end

    assert Message.read_receipt(jid, ["m1"]).body == ["m1"]
    assert Message.location(jid, 1, 2).body == %{latitude: 1, longitude: 2}
    assert Message.event(jid, "Meeting", 10).body == %{name: "Meeting", start_time: 10}

    for {type, make, field} <- [
          {:video, &Messages.build_video_proto/1, :videoMessage},
          {:sticker, &Messages.build_sticker_proto/1, :stickerMessage},
          {:audio, &Messages.build_audio_proto/1, :audioMessage}
        ] do
      source = upload(type)
      proto = make.(source)
      assert Map.fetch!(proto, field).directPath == source.direct_path
      assert Map.fetch!(proto, field).fileLength == source.file_length
    end

    assert Messages.build_location_proto(1, 2).locationMessage.degreesLongitude == 2
    anchor = %{id: "m1", from_me: false, timestamp: 123}

    request =
      Messages.build_history_request_proto(jid, anchor).protocolMessage.peerDataOperationRequestMessage.historySyncOnDemandRequest

    assert {request.chatJID, request.oldestMsgID, request.onDemandMsgCount} == {jid, "m1", 50}
  end

  @tag :tmp_dir
  test "file sources respect the exact size boundary and reject directories", %{tmp_dir: dir} do
    path = Path.join(dir, "upload")
    File.write!(path, "")
    assert {:ok, ""} = Media.read_source({:path, path}, max_bytes: 1)
    File.write!(path, "abc")
    assert {:ok, "abc"} = Media.read_source({:path, path}, max_bytes: 3)
    assert {:error, :media_too_large} = Media.read_source({:path, path}, max_bytes: 2)
    assert {:error, :invalid_media_file} = Media.read_source({:path, dir})
  end

  test "preparing an uploaded video as an image fails before contacting the transport" do
    message = Message.image("123@lid", upload(:video))

    assert {:error, {:media_type_mismatch, :image, :video}} =
             Content.prepare(self(), %{}, message)
  end

  test "a session that has stopped cannot accept an outgoing content command" do
    {pid, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}

    assert {:error, {:content_send_throw, :exit, {:noproc, _}}} =
             Content.send(pid, %{}, Message.location("123@lid", 1.0, 2.0))
  end

  test "binary previews and audio waveforms are bounded before upload" do
    for key <- [:jpeg_thumbnail, :waveform] do
      oversized = :binary.copy(<<0>>, 262_145)
      message = Message.image("123@lid", {:bytes, "image"}, [{key, oversized}])
      assert {:error, {:invalid_media_option, ^key}} = Content.validate(message)
    end
  end
end
