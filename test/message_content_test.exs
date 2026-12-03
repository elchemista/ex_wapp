defmodule ExWapp.Message.ContentTest do
  use ExUnit.Case, async: true

  alias ExWapp.Media.Ref
  alias ExWapp.Message.Content

  test "adapts a decoded media map to the canonical contract" do
    media = %Ref{type: :image, direct_path: "/media/image", metadata: %{}}

    canonical =
      Content.from_legacy(%{
        text: "caption",
        media: media,
        media_type: :image,
        content_type: :image
      })

    assert canonical.kind == :media
    assert canonical.media == media
    assert canonical.media_type == :image
    assert canonical.text == "caption"

    assert %{
             text: "caption",
             media: ^media,
             media_type: :image,
             content_type: :image,
             message_content_type: :user_message
           } = Content.to_legacy(canonical)
  end

  test "keeps failed encrypted content explicit instead of treating it as text" do
    canonical =
      Content.from_legacy(%{
        encrypted: true,
        enc_type: "msg",
        text: "(encrypted: msg)",
        decrypt_status: {:error, :no_session}
      })

    assert canonical.kind == :unsupported
    assert canonical.text == "(encrypted: msg)"
    assert canonical.diagnostics.decrypt_status == {:error, :no_session}
    assert canonical.diagnostics.enc_type == "msg"

    assert %{message_content_type: :unsupported, unsupported_content: diagnostics} =
             Content.to_legacy(canonical)

    assert diagnostics.encrypted
  end

  test "legacy structured, protocol and unrecognized records keep distinct canonical kinds" do
    alias ExWapp.Message.Content

    for key <- [:location, :contact, :event] do
      data = %{key => %{name: "value"}, text: "caption"}
      content = Content.from_legacy(data)
      assert content.kind == key
      assert Map.fetch!(content, key) == data[key]
      assert Map.take(Content.to_legacy(content), [key, :text]) == data
    end

    protocol = Content.from_legacy(%{message_content_type: :protocol, protocol_payload: <<1, 2>>})
    assert %{kind: :protocol, protocol_payload: <<1, 2>>} = protocol
    assert Content.from_legacy(%{}) == Content.new(:unsupported)
  end
end
