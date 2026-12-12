defmodule ExWapp.GroupManagementTest do
  use ExUnit.Case, async: true
  alias ExWapp.{Binary, Client, Groups, Store}
  alias ExWapp.Binary.Node
  @group "12345@g.us"
  @member "777@lid"

  defmodule Peer do
    use GenServer
    def start_link(arg), do: GenServer.start_link(__MODULE__, arg)
    def init(arg), do: {:ok, arg}
    def handle_call(:get_store, _, state), do: {:reply, state.store, state}

    def handle_call({:send_iq, iq, id, _timeout}, _, state) do
      send(state.owner, {:iq, Binary.decode!(Binary.encode!(iq))})
      [action] = iq.content

      response =
        case state.reply do
          :auto ->
            %Node{tag: "iq", attrs: %{"type" => "result", "id" => id}, content: children(action)}

          other ->
            other
        end

      reply =
        if match?(%Node{attrs: %{"type" => "error"}}, response),
          do: {:error, response},
          else: {:ok, response}

      {:reply, reply, state}
    end

    defp children(%{tag: action}) when action in ["query", "create"] do
      [
        %Node{
          tag: "group",
          attrs: %{"id" => "12345", "subject" => "Team"},
          content: [
            %Node{
              tag: "description",
              attrs: %{"id" => "D1"},
              content: [%Node{tag: "body", content: Binary.raw("Our team")}]
            },
            %Node{tag: "participant", attrs: %{"jid" => "777@lid", "type" => "admin"}}
          ]
        }
      ]
    end

    defp children(%{tag: action}) when action in ["add", "remove", "promote", "demote"],
      do: [
        %Node{
          tag: action,
          content: [%Node{tag: "participant", attrs: %{"jid" => "777@lid", "error" => "403"}}]
        }
      ]

    defp children(_), do: []
  end

  defp peer(reply \\ :auto) do
    store =
      Store.Memory.new(
        initial_data: %{
          lid_mapping: %{{:lid_to_pn, @member} => "1555@s.whatsapp.net"},
          tctokens: %{@member => %{token: "privacy", timestamp: System.system_time(:second)}}
        }
      )

    pid =
      start_supervised!(%{
        id: make_ref(),
        start: {Peer, :start_link, [%{owner: self(), store: store, reply: reply}]}
      })

    {pid,
     %{
       Client.new(store: store, transport: ExWapp.Client.Transport.Session)
       | metadata: %{session_pid: pid}
     }}
  end

  test "create and query all roles, and report individual member errors" do
    {pid, client} = peer()
    assert {:ok, %{jid: @group, subject: "Team"}} = Groups.create(pid, "Team", [@member, @member])

    assert_receive {:iq,
                    %{
                      attrs: %{"to" => to, "xmlns" => "w:g2"},
                      content: [%{tag: "create", content: [member | settings]}]
                    }}

    assert Enum.map(settings, & &1.tag) == [
             "member_add_mode",
             "member_share_group_history_mode",
             "ephemeral",
             "membership_approval_mode"
           ]

    assert to_string(to) == "g.us"
    assert to_string(member.attrs["phone_number"]) == "1555@s.whatsapp.net"
    assert [%Node{tag: "privacy"}] = member.content

    assert {:ok, %{description: "Our team", participants: [%{"type" => "admin"}]}} =
             Groups.info(client, @group)

    assert_receive {:iq, %{attrs: %{"type" => "get"}}}

    for action <- [:add, :remove, :promote, :demote] do
      tag = to_string(action)

      assert {:ok, [%{"error" => "403"}]} =
               Groups.update_participants(client, @group, action, [@member])

      assert_receive {:iq, %{content: [%{tag: ^tag, content: [member]}]}}
      assert to_string(member.attrs["jid"]) == @member
    end
  end

  test "metadata changes and leave preserve IQ destination, flags and prior description revision" do
    {pid, _} = peer()
    assert :ok = Groups.set_subject(pid, @group, "New")
    assert_receive {:iq, %{content: [%Node{tag: "subject", content: %Binary.Raw{data: "New"}}]}}

    for text <- ["About", ""] do
      assert :ok = Groups.set_description(pid, @group, text)
      assert_receive {:iq, %{content: [%{tag: "query"}]}}

      assert_receive {:iq,
                      %{
                        content: [
                          %{tag: "description", attrs: %{"prev" => "D1"} = attrs, content: body}
                        ]
                      }}

      if text == "",
        do: assert(attrs["delete"] == "true"),
        else: assert([%{tag: "body", content: %Binary.Raw{data: ^text}}] = body)
    end

    for {flag, lock, ann} <- [
          {true, "locked", "announcement"},
          {false, "unlocked", "not_announcement"}
        ] do
      assert :ok = Groups.set_locked(pid, @group, flag)
      assert_receive {:iq, %{content: [%{tag: ^lock}]}}
      assert :ok = Groups.set_announcement(pid, @group, flag)
      assert_receive {:iq, %{content: [%{tag: ^ann}]}}
    end

    assert :ok = Groups.leave(pid, @group)

    assert_receive {:iq,
                    %{
                      attrs: %{"to" => service},
                      content: [%{tag: "leave", content: [%{attrs: %{"id" => jid}}]}]
                    }}

    assert to_string(service) == "g.us"
    assert to_string(jid) == @group
  end

  test "invalid targets, malformed replies and server denials cannot report success" do
    {pid, _} = peer(%Node{tag: "iq", attrs: %{"type" => "result"}})
    assert {:error, :missing_group_node} = Groups.info(pid, @group)

    assert {:error, :missing_participant_result} =
             Groups.update_participants(pid, @group, :add, [@member])

    assert {:error, :invalid_group_subject} = Groups.create(pid, nil, [])
    assert {:error, :invalid_group_subject} = Groups.set_subject(pid, @group, " ")
    assert {:error, :invalid_participants} = Groups.create(pid, "Group", [])
    assert {:error, :invalid_participant} = Groups.create(pid, "Group", [@group])

    assert {:error, :invalid_participant_action} =
             Groups.update_participants(pid, @group, :archive, [@member])

    assert {:error, :invalid_group_jid} = Groups.leave(pid, @member)
    assert {:error, :group_session_required} = Groups.info(ExWapp.Testing.new(), @group)
    {denied, _} = peer(%Node{tag: "iq", attrs: %{"type" => "error"}})
    assert {:error, {:group_iq_error, _}} = Groups.leave(denied, @group)
    {bad, _} = peer(%Node{tag: "ack"})
    assert {:error, :invalid_group_response} = Groups.leave(bad, @group)
  end

  test "missing and plain description bodies are supported even without participants" do
    body = %Node{tag: "body", content: "Team info"}
    description = %Node{tag: "description", content: [body]}

    for {content, expected} <- [{nil, nil}, {[description], "Team info"}] do
      group = %Node{tag: "group", attrs: %{"id" => @group}, content: content}
      {pid, _} = peer(%Node{tag: "iq", attrs: %{"type" => "result"}, content: [group]})
      assert {:ok, %{description: ^expected, participants: []}} = Groups.info(pid, @group)
    end
  end

  test "queries propagate disconnection and a dead session during participant lookup" do
    pid = start_supervised!({ExWapp.Session.Worker, [store: Store.Memory, reconnect: false]})
    assert {:error, {:not_connected, :idle}} = Groups.info(pid, @group)
    stop_supervised!(ExWapp.Session.Worker)
    assert {:error, {:group_session_closed, _}} = Groups.info(pid, @group)

    assert {:error, {:group_session_closed, _}} =
             Groups.update_participants(pid, @group, :add, [@member])
  end
end
