defmodule ExWapp.Groups do
  @moduledoc """
  Group administration using the session's authenticated IQ router. Accepts a
  session PID or a connected session-backed client. Changes take effect when
  acknowledged by the server. Participant changes return the attributes for
  each participant, including any individual error code.
  """
  alias ExWapp.{Binary, Client, Messages}
  alias ExWapp.Binary.Node
  alias ExWapp.Session.{Account, JIDUtils}

  @type target :: pid() | Client.t()
  @type info :: %{
          jid: String.t(),
          subject: String.t() | nil,
          description: String.t() | nil,
          description_id: String.t() | nil,
          announcement: boolean(),
          locked: boolean(),
          participants: [map()],
          attributes: map()
        }
  @type action :: :add | :remove | :promote | :demote
  @typep result(value) :: {:ok, value} | {:error, term()}

  @doc "Creates a group and returns the group JID, subject and participant records."
  @spec create(target(), String.t(), [String.t()]) :: result(info())
  def create(target, subject, members) do
    with :ok <- subject_valid(subject),
         {:ok, nodes} <- participants(target, members, :add),
         {:ok, reply} <-
           query(target, "g.us", "set", %Node{
             tag: "create",
             attrs: %{"subject" => subject},
             content:
               nodes ++
                 [
                   %Node{tag: "member_add_mode", content: "all_member_add"},
                   %Node{tag: "member_share_group_history_mode", content: "all_member_share"},
                   %Node{tag: "ephemeral", attrs: %{"expiration" => "0"}},
                   %Node{
                     tag: "membership_approval_mode",
                     content: [%Node{tag: "group_join", attrs: %{"state" => "off"}}]
                   }
                 ]
           }) do
      group_info(reply)
    end
  end

  @doc "Fetches current membership, roles and group metadata."
  @spec info(target(), String.t()) :: result(info())
  def info(target, group) do
    with :ok <- group_valid(group),
         {:ok, reply} <-
           query(target, group, "get", %Node{tag: "query", attrs: %{"request" => "interactive"}}) do
      group_info(reply, group)
    end
  end

  @doc "Adds, removes, promotes or demotes participants in a group."
  @spec update_participants(target(), String.t(), action(), [String.t()]) :: result([map()])
  def update_participants(target, group, action, members)
      when action in [:add, :remove, :promote, :demote] do
    tag = Atom.to_string(action)

    with :ok <- group_valid(group),
         {:ok, nodes} <- participants(target, members, action),
         {:ok, reply} <- query(target, group, "set", %Node{tag: tag, content: nodes}),
         %Node{} = result <- child(reply, tag) do
      {:ok, participant_records(result)}
    else
      nil -> {:error, :missing_participant_result}
      error -> error
    end
  end

  def update_participants(_, _, _, _), do: {:error, :invalid_participant_action}

  @doc "Changes the group subject."
  @spec set_subject(target(), String.t(), String.t()) :: :ok | {:error, term()}
  def set_subject(target, group, subject) do
    with :ok <- subject_valid(subject),
         do: change(target, group, %Node{tag: "subject", content: Binary.raw(subject)})
  end

  @doc "Sets or clears the description using its current revision."
  @spec set_description(target(), String.t(), String.t()) :: :ok | {:error, term()}
  def set_description(target, group, text) when is_binary(text) do
    with {:ok, info} <- info(target, group) do
      attrs = %{"id" => Messages.generate_id()}
      attrs = if info.description_id, do: Map.put(attrs, "prev", info.description_id), else: attrs

      node =
        if text == "",
          do: %Node{tag: "description", attrs: Map.put(attrs, "delete", "true")},
          else: %Node{
            tag: "description",
            attrs: attrs,
            content: [%Node{tag: "body", content: Binary.raw(text)}]
          }

      change(target, group, node)
    end
  end

  @doc "Controls whether only administrators can send messages."
  @spec set_announcement(target(), String.t(), boolean()) :: :ok | {:error, term()}
  def set_announcement(target, group, enabled) when is_boolean(enabled),
    do:
      change(target, group, %Node{tag: if(enabled, do: "announcement", else: "not_announcement")})

  @doc "Controls whether only administrators can change group information."
  @spec set_locked(target(), String.t(), boolean()) :: :ok | {:error, term()}
  def set_locked(target, group, enabled) when is_boolean(enabled),
    do: change(target, group, %Node{tag: if(enabled, do: "locked", else: "unlocked")})

  @doc "Leaves a group."
  @spec leave(target(), String.t()) :: :ok | {:error, term()}
  def leave(target, group) do
    with :ok <- group_valid(group),
         {:ok, _} <-
           query(target, "g.us", "set", %Node{
             tag: "leave",
             content: [%Node{tag: "group", attrs: %{"id" => group}}]
           }) do
      :ok
    end
  end

  defp participants(target, members, action) when is_list(members) and members != [] do
    jids = members |> Enum.map(&JIDUtils.strip_device/1) |> Enum.uniq()

    if Enum.all?(jids, &(JIDUtils.identity(&1) |> valid_member?())) do
      with {:ok, store} <- member_store(target, action) do
        {:ok, Enum.map(jids, &participant_node(store, &1))}
      end
    else
      {:error, :invalid_participant}
    end
  end

  defp participants(_, _, _), do: {:error, :invalid_participants}
  defp valid_member?({user, domain}), do: user != "" and domain in ["s.whatsapp.net", "lid"]

  defp member_store(_target, action) when action != :add, do: {:ok, nil}
  defp member_store(%Client{store: store}, :add), do: {:ok, store}

  defp member_store(target, :add) do
    with {:ok, pid} <- session(target), do: {:ok, GenServer.call(pid, :get_store)}
  catch
    :exit, reason -> {:error, {:group_session_closed, reason}}
  end

  defp participant_node(nil, jid), do: %Node{tag: "participant", attrs: %{"jid" => jid}}

  defp participant_node(store, jid) do
    pn = Account.load_lid_mapping(store)[{:lid_to_pn, jid}]
    attrs = if pn, do: %{"jid" => jid, "phone_number" => pn}, else: %{"jid" => jid}

    privacy =
      for node <- Account.maybe_append_tctoken([], jid, store), do: %{node | tag: "privacy"}

    %Node{tag: "participant", attrs: attrs, content: if(privacy != [], do: privacy)}
  end

  defp change(target, group, node) do
    with :ok <- group_valid(group), {:ok, _} <- query(target, group, "set", node), do: :ok
  end

  defp group_valid(group) do
    case JIDUtils.identity(group) do
      {user, "g.us"} when user != "" -> :ok
      _ -> {:error, :invalid_group_jid}
    end
  end

  defp subject_valid(text) when is_binary(text) do
    if String.trim(text) != "", do: :ok, else: {:error, :invalid_group_subject}
  end

  defp subject_valid(_), do: {:error, :invalid_group_subject}

  defp session(%Client{transport: ExWapp.Client.Transport.Session, metadata: %{session_pid: pid}})
       when is_pid(pid), do: {:ok, pid}

  defp session(pid) when is_pid(pid), do: {:ok, pid}
  defp session(_), do: {:error, :group_session_required}

  defp query(target, to, type, node) do
    with {:ok, pid} <- session(target) do
      id = Messages.generate_id()

      iq = %Node{
        tag: "iq",
        attrs: %{"to" => to, "xmlns" => "w:g2", "id" => id, "type" => type},
        content: [node]
      }

      case GenServer.call(pid, {:send_iq, iq, id, 30_000}, 31_000) do
        {:ok, %Node{tag: "iq", attrs: %{"type" => "result"}} = reply} -> {:ok, reply}
        {:error, %Node{attrs: %{"type" => "error"}} = reply} -> {:error, {:group_iq_error, reply}}
        {:error, _} = error -> error
        _ -> {:error, :invalid_group_response}
      end
    end
  catch
    :exit, reason -> {:error, {:group_session_closed, reason}}
  end

  defp group_info(reply, fallback \\ nil) do
    case child(reply, "group") do
      %Node{} = group ->
        raw_id = to_string(group.attrs["id"] || fallback || "")
        jid = if String.contains?(raw_id, "@"), do: raw_id, else: raw_id <> "@g.us"

        with :ok <- group_valid(jid) do
          description = child(group, "description")

          {:ok,
           %{
             jid: jid,
             subject: group.attrs["subject"],
             participants: participant_records(group),
             description_id: description && description.attrs["id"],
             description: description_body(child(description, "body")),
             announcement: child(group, "announcement") != nil,
             locked: child(group, "locked") != nil,
             attributes: group.attrs
           }}
        end

      nil ->
        {:error, :missing_group_node}
    end
  end

  defp description_body(%Node{content: %Binary.Raw{data: data}}), do: data
  defp description_body(%Node{content: text}) when is_binary(text), do: text
  defp description_body(_), do: nil

  defp participant_records(%Node{content: children}) when is_list(children),
    do: for(%Node{tag: "participant", attrs: attrs} <- children, do: attrs)

  defp participant_records(_), do: []

  defp child(%Node{content: children}, tag) when is_list(children),
    do: Enum.find(children, &match?(%Node{tag: ^tag}, &1))

  defp child(_, _), do: nil
end
