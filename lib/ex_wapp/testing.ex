defmodule ExWapp.Testing do
  @moduledoc """
  An offline transport for testing bots with the normal ExWapp client API.

      client = ExWapp.Testing.new()
      {:ok, client} = ExWapp.connect(client)
      {:ok, client, [event]} = ExWapp.Testing.incoming(client, "123@lid", "hello")
      {:ok, _client, _id} = ExWapp.send_message(client, to: event.payload.jid, text: "hi")

  Each client has its own in-memory history. Accepted outbound commands are
  delivered to the owner as `{:ex_wapp_sent, session_id, message}`. Pass
  `:owner` to capture a bot running in another process and `:events` to use
  the application's normal event handler. Connection, pairing and delivery
  are simulated locally.
  """
  @behaviour ExWapp.Client.Transport
  alias ExWapp.{Chat, Client, Event, Message}
  alias ExWapp.Message.{Content, Interactive}
  alias ExWapp.Session.Outbound.Command

  @spec new(keyword()) :: Client.t()
  def new(opts \\ []) do
    Client.new(
      session_id: opts[:session_id],
      store:
        {ExWapp.Store.Memory,
         initial_data: %{client_info: %{jid: "1@s.whatsapp.net", lid: "1@lid"}}},
      transport: __MODULE__,
      events: Keyword.get(opts, :events, ExWapp.Events.Noop),
      metadata: %{owner: Keyword.get(opts, :owner, self())}
    )
  end

  @doc "Injects text or typed content and dispatches the normal client event. For groups, pass the sender as `:participant`."
  @spec incoming(Client.t(), String.t(), String.t() | Content.t(), keyword()) :: tuple()
  def incoming(client, jid, body, opts \\ [])

  def incoming(%Client{transport: __MODULE__} = client, jid, text, opts)
      when is_binary(jid) and is_binary(text) do
    ExWapp.receive_message(client, {:text, jid, text}, opts)
  end

  def incoming(%Client{transport: __MODULE__} = client, jid, %Content{} = content, opts)
      when is_binary(jid), do: ExWapp.receive_message(client, {:content, jid, content}, opts)

  @impl true
  def connect(client), do: {:ok, %{client | status: :connected}}
  @impl true
  def disconnect(client), do: {:ok, %{client | status: :disconnected}}
  @impl true
  def pair(client), do: {:ok, client, {:offline, client.session_id}}

  @impl true
  def send_message(%{status: :connected} = client, %Message{} = message) do
    with {:ok, command} <- Command.prepare(message),
         {:ok, raw} <- outgoing_raw(command, client.store),
         :ok <-
           Chat.add_message(client.store, command.to, %{
             id: command.id,
             text: if(command.type == :text, do: command.body),
             from_me: true,
             timestamp: System.system_time(:second),
             status: :sent,
             participant: nil,
             raw: raw
           }) do
      send(client.metadata.owner, {:ex_wapp_sent, client.session_id, command})
      {:ok, client, command.id}
    end
  end

  def send_message(%{status: status}, _), do: {:error, {:not_connected, status}}

  defp outgoing_raw(%Message{type: type} = command, store)
       when type in [:poll, :poll_vote, :edit, :revoke, :album] do
    with {:ok, _proto, opts} <-
           Interactive.prepare(type, command.body, command.to, %{store: store}, command.opts),
         do: {:ok, Keyword.fetch!(opts, :outgoing_raw)}
  end

  defp outgoing_raw(command, _store), do: {:ok, %{content_type: command.type}}

  @impl true
  def receive_message(%{status: :connected} = client, {:text, jid, text}, opts) do
    receive_message(client, {:content, jid, Content.new(:text, text: text)}, opts)
  end

  def receive_message(%{status: :connected} = client, {:content, jid, %Content{} = content}, opts) do
    message = %{
      id: Keyword.get_lazy(opts, :id, &ExWapp.Messages.generate_id/0),
      text: content.text,
      content: content,
      from_me: false,
      participant: opts[:participant],
      raw: nil,
      status: :received,
      timestamp: Keyword.get(opts, :timestamp, System.system_time(:second))
    }

    with :ok <- Chat.add_message(client.store, jid, message) do
      event =
        Event.new(:message_received, %{jid: jid, message: message}, session_id: client.session_id)

      {:ok, client, [event]}
    end
  end

  def receive_message(%{status: :connected}, _, _), do: {:error, :invalid_offline_message}
  def receive_message(%{status: status}, _, _), do: {:error, {:not_connected, status}}

  @impl true
  def get_message(client, jid, id), do: {:ok, Chat.find_message(client.store, jid, id)}
  @impl true
  def stream_messages(client, jid, opts), do: {:ok, Chat.stream_messages(client.store, jid, opts)}
  @impl true
  def get_messages(client, jid, opts), do: {:ok, Chat.messages(client.store, jid, opts)}
  @impl true
  def list_chats(client), do: {:ok, Chat.list(client.store)}
  @impl true
  def list_groups(client), do: {:ok, Chat.list_groups(client.store)}
end
