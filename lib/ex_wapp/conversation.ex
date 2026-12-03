defmodule ExWapp.Conversation do
  @moduledoc false
  alias ExWapp.{Client, Message, Session}
  alias ExWapp.Session.Outbound.Command

  def send_poll(target, jid, name, options, opts) do
    dispatch(
      target,
      command(
        :poll,
        jid,
        %{name: name, options: options, max_selections: Keyword.get(opts, :max_selections, 1)},
        opts
      )
    )
  end

  def send_poll_vote(target, jid, id, choices, opts),
    do: dispatch(target, command(:poll_vote, jid, %{id: id, choices: choices}, opts))

  def edit_message(target, jid, id, text, opts),
    do: dispatch(target, command(:edit, jid, %{id: id, text: text}, opts))

  def revoke_message(target, jid, id, opts),
    do: dispatch(target, command(:revoke, jid, %{id: id}, opts))

  def send_album(target, jid, [_, _ | _] = items, opts) when is_list(items) do
    with {:ok, children} <- album_children(jid, items),
         counts = %{
           images: Enum.count(children, &(&1.type == :image)),
           videos: Enum.count(children, &(&1.type == :video))
         },
         {:ok, next, parent} <- send_one(target, command(:album, jid, counts, opts)) do
      send_children(next, parent, children, [])
    end
  end

  def send_album(_, _, _, _), do: {:error, :invalid_album}

  defp album_children(jid, items) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case album_child(jid, item) do
        {:ok, child} -> {:cont, {:ok, [child | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, children} -> {:ok, Enum.reverse(children)}
      error -> error
    end
  end

  defp album_child(jid, {type, source}), do: album_child(jid, {type, source, []})

  defp album_child(jid, {type, source, opts}) when type in [:image, :video] and is_list(opts) do
    if Keyword.keyword?(opts),
      do: Command.prepare(command(type, jid, source, opts)),
      else: {:error, :invalid_send_options}
  end

  defp album_child(_, _), do: {:error, :invalid_album_item}

  defp send_children(target, parent, [], sent) do
    result = %{id: parent, children: Enum.reverse(sent)}
    if is_struct(target, Client), do: {:ok, target, result}, else: {:ok, result}
  end

  defp send_children(target, parent, [child | rest], sent) do
    case send_one(target, %{child | opts: Keyword.put(child.opts, :album_id, parent)}) do
      {:ok, next, id} -> send_children(next, parent, rest, [id | sent])
      error -> {:error, {:partial_album, parent, Enum.reverse(sent), error}}
    end
  end

  defp send_one(target, msg) do
    case dispatch(target, msg) do
      {:ok, client, id} -> {:ok, client, id}
      {:ok, id} -> {:ok, target, id}
      error -> error
    end
  end

  defp dispatch(%Client{} = client, message),
    do: Client.API.send_client_message(message, client, message.type)

  defp dispatch(session, message), do: Session.send_message(session, message)

  defp command(type, jid, body, opts),
    do: %Message{
      type: type,
      to: jid,
      body: body,
      id: opts[:id],
      metadata: Keyword.get(opts, :metadata, %{}),
      opts: Keyword.drop(opts, [:id, :metadata])
    }
end
