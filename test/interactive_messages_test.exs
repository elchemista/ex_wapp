defmodule ExWapp.InteractiveMessagesTest do
  use ExUnit.Case, async: true
  alias ExWapp.{Chat, Media, Message, Poll, Store, Testing}
  alias ExWapp.Binary.Node
  alias ExWapp.Message.Handler.Inbound.{Content, Publisher}
  alias ExWapp.Session.MessageNode
  alias ExWapp.Session.Outbound.Content, as: Outbound
  alias WAWebProtobufsE2E.Message, as: Proto

  @jid "100@lid"
  @voter "200@lid"

  setup do
    client = Testing.new(session_id: "bot")
    {:ok, client} = ExWapp.connect(client)
    :ok = Store.put(client.store, :client_info, %{jid: "1555@s.whatsapp.net", lid: @voter})
    %{client: client, state: %{store: client.store}}
  end

  test "an offline bot receives, replies, reads history and disconnects", %{client: client} do
    {:ok, client, [event]} = Testing.incoming(client, @jid, "question", id: "in", timestamp: 5)
    assert event.payload.message.id == "in"
    assert event.payload.jid == @jid
    assert {:ok, client, "out"} = ExWapp.send_message(client, to: @jid, text: "answer", id: "out")
    assert_receive {:ex_wapp_sent, "bot", %Message{id: "out", body: "answer"}}
    assert {:ok, rows} = ExWapp.get_messages(client, @jid)
    assert Enum.sort(Enum.map(rows, & &1.text)) == ["answer", "question"]
    assert {:ok, [_]} = ExWapp.list_chats(client)
    assert {:ok, []} = ExWapp.list_groups(client)
    assert {:ok, _, {:offline, "bot"}} = ExWapp.pair(client)
    assert {:ok, disconnected} = ExWapp.disconnect(client)
    assert {:error, _, _} = Testing.incoming(disconnected, @jid, "late")
    assert {:error, _, _} = ExWapp.send_message(disconnected, to: @jid, text: "late")
    assert {:error, _, _} = ExWapp.receive_message(client, :invalid)
  end

  test "poll creation survives wire encoding and its votes authenticate against the chat's original",
       %{client: client, state: state} do
    assert {:ok, _, "P"} = ExWapp.send_poll(client, @jid, "When?", ["Mon", "Tue"], id: "P")
    assert_receive {:ex_wapp_sent, _, command}
    assert {:ok, proto, opts} = Outbound.prepare(nil, state, command)
    assert opts[:message_node_type] == "poll"
    poll = decode(proto)
    assert poll.kind == :poll
    assert poll.details.options == ["Mon", "Tue"]
    assert byte_size(poll.details.secret) == 32

    assert %{raw: %{details: %{secret: original_secret}}} =
             Chat.find_message(state.store, @jid, "P")

    assert byte_size(original_secret) == 32
    assert {:ok, _, _} = ExWapp.send_poll_vote(client, @jid, "P", ["Mon"])
    assert_receive {:ex_wapp_sent, _, %Message{type: :poll_vote}}
    assert %Node{content: [_, %Node{attrs: %{"polltype" => "creation"}}]} = wire_node(opts)

    assert {:ok, _, [_]} = Testing.incoming(client, @jid, poll, id: "received", timestamp: 42)

    assert {:ok, _, [_]} = Testing.incoming(client, "42@g.us", poll, id: "incomplete")

    assert {:error, :missing_poll_identity} =
             Outbound.prepare(nil, state, %Message{
               type: :poll_vote,
               to: "42@g.us",
               body: %{id: "incomplete", choices: ["Mon"]}
             })

    for choices <- [["Tue"], []] do
      {:ok, _, _} = ExWapp.send_poll_vote(client, @jid, "received", choices)
      assert_receive {:ex_wapp_sent, _, vote_cmd}
      assert {:ok, vote_proto, opts} = Outbound.prepare(nil, state, vote_cmd)
      assert vote_proto.pollUpdateMessage.pollCreationMessageKey.fromMe == false

      assert %Node{
               content: [
                 %Node{attrs: %{"decrypt-fail" => "hide"}},
                 %Node{tag: "meta", attrs: %{"polltype" => "vote"}}
               ]
             } = wire_node(opts)

      vote = decode(vote_proto)
      assert {:ok, ^choices} = Poll.decrypt_vote(poll.details, vote.details, @jid, @voter)
      assert {:error, _} = Poll.decrypt_vote(poll.details, vote.details, @jid, "wrong@lid")

      env = %{
        id: "vote",
        from: @jid,
        participant: @voter,
        from_me: false,
        timestamp: 50,
        type: "poll",
        attrs: %{}
      }

      assert {:published, %{content: %{details: %{choices: ^choices}}}} =
               Publisher.publish(%{content: vote}, env, nil, state)

      own_copy = %{env | from_me: true, participant: nil, id: "own-copy"}

      assert {:published, %{content: %{details: %{choices: ^choices}}}} =
               Publisher.publish(%{content: vote}, own_copy, nil, state)
    end

    for {id, choices, reason} <- [
          {"missing", [], :poll_not_found},
          {"received", ["Mon", "Tue"], :invalid_poll_choices},
          {"received", ["other"], :invalid_poll_choices}
        ] do
      assert {:error, ^reason} =
               Outbound.prepare(nil, state, %Message{
                 type: :poll_vote,
                 to: @jid,
                 body: %{id: id, choices: choices}
               })
    end

    refute Poll.valid?(%{name: "?", options: ["a", "a"], max_selections: 1})
    assert {:error, _, _} = ExWapp.send_poll(client, @jid, "?", [], [])
  end

  test "independent AES-GCM vector authenticates the voter and handles malformed input" do
    secret = :binary.list_to_bin(Enum.to_list(0..31))
    poll = %{name: "?", options: ["yes", "no"], max_selections: 1, secret: secret}

    bytes =
      Base.decode16!(
        "1a8b14a3175c959a3dc855ecdf24872a178843a9aa0105fc46af8e28d0fbd1f3ae2c3cc4e2e38928bf82efef86612f759753",
        case: :lower
      )

    vote = %{id: "P-1", iv: :binary.list_to_bin(Enum.to_list(0..11)), ciphertext: bytes}
    assert {:ok, ["yes"]} = Poll.decrypt_vote(poll, vote, "100:5@lid", @voter)

    assert {:error, :invalid_poll_vote} =
             Poll.decrypt_vote(poll, %{vote | id: "P-2"}, @jid, @voter)

    assert {:error, :invalid_poll_vote} =
             Poll.decrypt_vote(poll, %{vote | ciphertext: <<>>}, @jid, @voter)
  end

  test "edit and revoke keep the target ID separate from the operation ID", %{
    client: client,
    state: state
  } do
    for {kind, attr, result} <- [
          {:edit, "1", ExWapp.edit_message(client, @jid, "original", "corrected", id: "op1")},
          {:revoke, "7", ExWapp.revoke_message(client, @jid, "original", id: "op2")}
        ] do
      assert {:ok, _, operation} = result
      assert_receive {:ex_wapp_sent, _, %Message{type: ^kind, id: ^operation} = cmd}
      assert {:ok, proto, opts} = Outbound.prepare(nil, state, cmd)
      assert %Node{attrs: %{"edit" => ^attr}} = wire_node(opts)
      assert %{kind: ^kind, details: %{id: "original"}} = content = decode(proto)
      if kind == :edit, do: assert(content.details.text == "corrected")

      assert Message.Content.from_legacy(Message.Content.to_legacy(content)).details ==
               content.details
    end
  end

  test "album validates every item before dispatch and attaches each child to the same parent", %{
    client: client,
    state: state
  } do
    image = %Media.Upload{type: :image}
    video = %Media.Upload{type: :video}
    assert {:error, :invalid_album} = ExWapp.send_album(client, @jid, [image])

    assert {:error, :invalid_album_item} =
             ExWapp.send_album(client, @jid, [{:image, image}, :unknown])

    assert {:error, {:media_type_mismatch, :image, :video}} =
             ExWapp.send_album(client, @jid, [{:image, image}, {:image, video}])

    refute_received {:ex_wapp_sent, _, _}

    assert {:ok, _, %{id: "album", children: ids}} =
             ExWapp.send_album(client, @jid, [{:image, image}, {:video, video}], id: "album")

    assert_receive {:ex_wapp_sent, _, parent}
    assert {:ok, parent_proto, _} = Outbound.prepare(nil, state, parent)
    assert %{kind: :album, details: %{images: 1, videos: 1}} = decode(parent_proto)

    for id <- ids do
      assert_receive {:ex_wapp_sent, _, %Message{id: ^id} = cmd}
      assert {:ok, proto, _} = Outbound.prepare(nil, state, cmd)
      assert proto.messageContextInfo.messageAssociation.parentMessageKey."ID" == "album"
      assert decode(proto).album_id == "album"
    end
  end

  test "a group administrator can request a participant's message revocation", %{
    client: client,
    state: state
  } do
    assert {:ok, _, _} = ExWapp.revoke_message(client, "42@g.us", "T", participant: "333:7@lid")
    assert_receive {:ex_wapp_sent, _, cmd}
    assert {:ok, proto, opts} = Outbound.prepare(nil, state, cmd)
    assert proto.protocolMessage.key.fromMe == false
    assert proto.protocolMessage.key.participant == "333@lid"
    assert wire_node(opts).attrs["edit"] == "8"
    assert {:error, _, _} = ExWapp.revoke_message(client, @jid, "T", participant: "333@lid")
  end

  test "an album interrupted after the first child returns its IDs for resuming" do
    caller = self()

    task =
      Task.async(fn ->
        ExWapp.send_album(
          caller,
          @jid,
          [
            {:image, {:bytes, <<1>>}, [id: "first", caption: "caption"]},
            {:video, {:bytes, <<2>>}}
          ],
          id: "parent"
        )
      end)

    assert_receive {:"$gen_call", parent_from,
                    {:send_message, %Message{type: :album, id: "parent"}}},
                   2_000

    GenServer.reply(parent_from, {:ok, "parent"})

    assert_receive {:"$gen_call", child_from,
                    {:send_message, %Message{type: :image, id: "first"} = child}},
                   2_000

    assert child.opts[:caption] == "caption"
    assert child.opts[:album_id] == "parent"
    GenServer.reply(child_from, {:ok, "first"})
    assert_receive {:"$gen_call", failed_from, {:send_message, %Message{type: :video}}}, 2_000
    GenServer.reply(failed_from, {:error, :disconnected})

    assert {:error, {:partial_album, "parent", ["first"], {:error, :disconnected}}} =
             Task.await(task)
  end

  defp decode(proto) do
    {bytes, _} = Proto.encode!(proto)
    Content.decode_plaintext(IO.iodata_to_binary(bytes))
  end

  defp wire_node(opts),
    do:
      MessageNode.apply_outbound_options(
        %Node{tag: "message", content: [%Node{tag: "enc"}]},
        opts
      )

  test "group votes use the original creator and ignore an unauthenticated voter", %{
    client: client,
    state: state
  } do
    group = "42@g.us"
    assert {:ok, _, "P"} = ExWapp.send_poll(client, group, "When?", ["Mon", "Tue"], id: "P")
    assert_receive {:ex_wapp_sent, _, command}
    assert {:ok, proto, _} = Outbound.prepare(nil, state, command)
    poll = decode(proto)

    {:ok, _, [_]} =
      Testing.incoming(client, group, poll, id: "received", participant: "100:1@lid")

    original = Chat.find_message(state.store, group, "P")

    :ok =
      Store.upsert_messages(state.store, group, [
        %{original | raw: Map.put(original.raw, :poll_creator, @voter)}
      ])

    for {id, creator} <- [{"received", @jid}, {"P", @voter}] do
      vote = %Message{type: :poll_vote, to: group, body: %{id: id, choices: ["Mon"]}}
      assert {:ok, proto, _} = Outbound.prepare(nil, state, vote)
      assert proto.pollUpdateMessage.pollCreationMessageKey.participant == creator
      message = %{content: decode(proto), from_me: false}
      assert ^message = Message.Interactive.resolve_vote(message, state.store, group, "999@lid")

      assert %{content: %{details: %{choices: ["Mon"]}}} =
               Message.Interactive.resolve_vote(message, state.store, group, @voter)
    end

    {:ok, _, [_]} = Testing.incoming(client, group, "ordinary text", id: "text")

    assert {:error, :poll_not_found} =
             Message.Interactive.prepare(:poll_vote, %{id: "text", choices: []}, group, state, [])

    assert {:error, {:invalid_content, :poll_vote}} =
             Message.Interactive.validate(:poll_vote, %{id: ""})
  end
end
