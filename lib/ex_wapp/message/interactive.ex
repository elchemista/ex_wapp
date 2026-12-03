defmodule ExWapp.Message.Interactive do
  @moduledoc false
  alias ExWapp.{Chat, JID, Messages, Poll}
  alias ExWapp.Message.Handler.Wire.ContentDecoder
  alias ExWapp.Session.{Account, JIDUtils}
  alias WACommon.MessageKey

  alias WAWebProtobufsE2E.{
    AlbumMessage,
    FutureProofMessage,
    Message,
    MessageAssociation,
    MessageContextInfo,
    PollCreationMessage,
    PollUpdateMessage,
    ProtocolMessage
  }

  def validate(:poll, poll), do: if(Poll.valid?(poll), do: :ok, else: {:error, :invalid_poll})

  def validate(:poll_vote, %{id: id, choices: choices})
      when is_binary(id) and id != "" and is_list(choices), do: :ok

  def validate(:edit, %{id: id, text: text})
      when is_binary(id) and id != "" and is_binary(text) and text != "", do: :ok

  def validate(:revoke, %{id: id}) when is_binary(id) and id != "", do: :ok

  def validate(:album, %{images: i, videos: v})
      when is_integer(i) and i >= 0 and is_integer(v) and v >= 0 and i + v >= 2, do: :ok

  def validate(type, _), do: {:error, {:invalid_content, type}}

  def prepare(:poll, poll, _jid, _state, opts) do
    secret = :crypto.strong_rand_bytes(32)

    proto = %Message{
      messageContextInfo: %MessageContextInfo{messageSecret: secret},
      pollCreationMessage: %PollCreationMessage{
        name: poll.name,
        selectableOptionsCount: poll.max_selections,
        options: Enum.map(poll.options, &%PollCreationMessage.Option{optionName: &1})
      }
    }

    prepared(proto, :poll, Map.put(poll, :secret, secret), opts)
  end

  def prepare(:poll_vote, %{id: id, choices: choices}, jid, state, opts) do
    with %{from_me: own?} = original <- Chat.find_message(state.store, jid, id),
         %{} = poll <- poll_details(original),
         creator <- poll_creator(state.store, original, jid),
         voter <- Account.local_account_sender_identity_for_destination(state.store, creator),
         {:ok, vote} <- Poll.encrypt_vote(poll, id, creator, voter, choices) do
      key = %MessageKey{
        remoteJID: jid,
        ID: id,
        fromMe: own?,
        participant: if(JID.group?(jid), do: creator)
      }

      proto = %Message{
        pollUpdateMessage: %PollUpdateMessage{
          pollCreationMessageKey: key,
          vote: vote,
          senderTimestampMS: System.system_time(:millisecond)
        }
      }

      prepared(proto, :poll_vote, %{id: id, choices: choices}, opts)
    else
      {:error, _} = error -> error
      _ -> {:error, :poll_not_found}
    end
  end

  def prepare(:edit, %{id: id, text: text} = details, jid, _state, opts) do
    edit = %ProtocolMessage{
      type: :MESSAGE_EDIT,
      key: own_key(jid, id),
      editedMessage: Messages.build_text_proto(text),
      timestampMS: System.system_time(:millisecond)
    }

    prepared(
      %Message{editedMessage: %FutureProofMessage{message: %Message{protocolMessage: edit}}},
      :edit,
      details,
      opts
    )
  end

  def prepare(:revoke, %{id: id} = details, jid, state, opts) do
    with {:ok, key} <- revoke_key(jid, id, opts[:participant], state.store) do
      proto = %Message{protocolMessage: %ProtocolMessage{type: :REVOKE, key: key}}
      prepared(proto, :revoke, Map.put(details, :participant, key.participant), opts)
    end
  end

  def prepare(:album, counts, _jid, _state, opts) do
    prepared(
      %Message{
        albumMessage: %AlbumMessage{
          expectedImageCount: counts.images,
          expectedVideoCount: counts.videos
        }
      },
      :album,
      counts,
      opts
    )
  end

  def associate(%Message{} = proto, jid, parent_id)
      when is_binary(parent_id) and parent_id != "" do
    ctx = proto.messageContextInfo || %MessageContextInfo{}

    assoc = %MessageAssociation{
      associationType: :MEDIA_ALBUM,
      parentMessageKey: own_key(jid, parent_id)
    }

    %{proto | messageContextInfo: %{ctx | messageAssociation: assoc}}
  end

  def associate(proto, _, _), do: proto

  def album_parent(%Message{
        messageContextInfo: %{
          messageAssociation: %{
            associationType: :MEDIA_ALBUM,
            parentMessageKey: %MessageKey{} = key
          }
        }
      }),
      do: key."ID"

  def album_parent(_), do: nil

  def decode(%Message{
        editedMessage: %{
          message: %Message{protocolMessage: %ProtocolMessage{type: :MESSAGE_EDIT}} = wrapped
        }
      }),
      do: decode(wrapped)

  def decode(%Message{
        protocolMessage: %{
          type: :MESSAGE_EDIT,
          key: %MessageKey{} = key,
          editedMessage: %Message{} = edited
        }
      }),
      do:
        {:edit,
         %{
           id: key."ID",
           text: ContentDecoder.message_text(edited, &is_binary/1)
         }}

  def decode(%Message{protocolMessage: %{type: :REVOKE, key: %MessageKey{} = key}}),
    do: {:revoke, %{id: key."ID", participant: key.participant}}

  def decode(%Message{albumMessage: %AlbumMessage{} = album}),
    do: {:album, %{images: album.expectedImageCount || 0, videos: album.expectedVideoCount || 0}}

  def decode(%Message{
        pollUpdateMessage: %{pollCreationMessageKey: %MessageKey{} = key, vote: %{} = vote}
      }),
      do:
        {:poll_vote,
         %{
           id: key."ID",
           iv: vote.encIV,
           ciphertext: vote.encPayload,
           participant: key.participant
         }}

  def decode(%Message{} = msg) do
    case poll_creation(msg) do
      %PollCreationMessage{} = poll ->
        {:poll,
         %{
           name: poll.name,
           max_selections: poll.selectableOptionsCount || 0,
           options: Enum.map(poll.options, & &1.optionName),
           secret: (msg.messageContextInfo && msg.messageContextInfo.messageSecret) || poll.encKey
         }}

      nil ->
        nil
    end
  end

  defp poll_creation(message) do
    message.pollCreationMessage || message.pollCreationMessageV2 || message.pollCreationMessageV3 ||
      message.pollCreationMessageV5 || message.pollCreationMessageV6
  end

  defp revoke_key(jid, id, nil, _store), do: {:ok, own_key(jid, id)}

  defp revoke_key(jid, id, participant, store) do
    sender = JIDUtils.strip_device(participant)

    case {JID.group?(jid), JIDUtils.identity(sender)} do
      {true, {_, domain}} when domain in ["lid", "s.whatsapp.net"] ->
        own? =
          sender in [Account.local_account_base_jid(store), Account.local_account_lid_jid(store)]

        {:ok,
         %MessageKey{remoteJID: jid, ID: id, fromMe: own?, participant: unless(own?, do: sender)}}

      _ ->
        {:error, :invalid_revoke_participant}
    end
  end

  defp own_key(jid, id), do: %MessageKey{remoteJID: jid, ID: id, fromMe: true}
  # The authenticated envelope identifies the voter. The target key on its own
  # cannot establish who cast a vote.
  def resolve_vote(
        %{content: %{kind: :poll_vote, details: vote} = content} = message,
        store,
        jid,
        sender
      )
      when not is_nil(store) do
    with %{} = original <- Chat.find_message(store, jid, vote.id),
         %{} = poll <- poll_details(original),
         creator <- poll_creator(store, original, jid),
         voter <-
           if(message.from_me,
             do: Account.local_account_sender_identity_for_destination(store, creator),
             else: sender
           ),
         {:ok, selected} <-
           decrypt_for_aliases(poll, vote, creator, voter, Account.load_lid_mapping(store)) do
      %{message | content: %{content | details: Map.put(vote, :choices, selected)}}
    else
      _ -> message
    end
  end

  def resolve_vote(message, _, _, _), do: message

  defp decrypt_for_aliases(poll, vote, creator, voter, mapping) do
    pairs =
      for c <- JIDUtils.related_bases(creator, mapping),
          v <- JIDUtils.related_bases(voter, mapping),
          do: {c, v}

    Enum.reduce_while(pairs, {:error, :invalid_poll_vote}, fn {c, v}, error ->
      case Poll.decrypt_vote(poll, vote, c, v) do
        {:ok, _} = choices -> {:halt, choices}
        _ -> {:cont, error}
      end
    end)
  end

  defp poll_details(%{content: %{kind: :poll, details: poll}}), do: poll
  defp poll_details(%{raw: %{content_type: :poll, details: poll}}), do: poll
  defp poll_details(_), do: nil

  defp poll_creator(_store, %{from_me: true, raw: %{poll_creator: creator}}, _jid)
       when is_binary(creator) and creator != "", do: creator

  defp poll_creator(_store, %{participant: participant}, _jid) when not is_nil(participant),
    do: JIDUtils.strip_device(participant)

  defp poll_creator(store, %{from_me: true}, jid),
    do: Account.local_account_sender_identity_for_destination(store, jid)

  defp poll_creator(_store, _original, jid) do
    if JID.group?(jid), do: "", else: JIDUtils.strip_device(jid)
  end

  defp prepared(proto, type, details, opts) do
    wire_type = if type in [:poll, :poll_vote], do: "poll", else: "text"

    opts =
      Keyword.merge(opts,
        message_node_type: wire_type,
        interactive_type:
          if(type == :revoke and details[:participant], do: :admin_revoke, else: type),
        outgoing_raw: %{content_type: type, details: details}
      )

    {:ok, proto, opts}
  end
end
