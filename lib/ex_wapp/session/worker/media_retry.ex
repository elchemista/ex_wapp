defmodule ExWapp.Session.Worker.MediaRetry do
  @moduledoc false

  alias ExWapp.{Media, Store}
  alias ExWapp.Session.{Account, OutboundQueue}
  alias ExWapp.Session.Worker.{Pending, SendRecovery}

  def request(message_id, opts, from, %{status: status} = state)
      when status in [:connected, :syncing] and is_binary(message_id) and is_list(opts) do
    with false <- Map.has_key?(state.pending.pending_media_retries, message_id),
         {chat_jid, message} <- Store.find_message_by_id(state.store, message_id),
         %Media.Ref{media_key: media_key} = ref <- message_media_ref(message),
         :ok <- validate_retry_media_key(media_key),
         own_jid when is_binary(own_jid) and own_jid != "" <-
           Account.local_account_base_jid(state.store) do
      receipt =
        Media.build_retry_receipt(
          message_id,
          own_jid,
          chat_jid,
          Map.get(message, :from_me, false) == true,
          SendRecovery.normalize_retry_participant(Map.get(message, :participant)),
          media_key
        )

      timeout_ms = retry_media_timeout(opts)
      timer = Process.send_after(self(), {:media_retry_timeout, message_id}, timeout_ms)

      pending = %{
        from: from,
        timer: timer,
        media_key: media_key,
        ref: ref,
        message: message,
        chat_jid: chat_jid
      }

      OutboundQueue.enqueue_node(state.outbound_queue, receipt)

      {:noreply,
       Pending.put(
         state,
         :pending_media_retries,
         Map.put(state.pending.pending_media_retries, message_id, pending)
       )}
    else
      true -> {:reply, {:error, :media_retry_already_pending}, state}
      nil -> {:reply, {:error, :message_not_found}, state}
      %Media.Ref{} -> {:reply, {:error, :invalid_media_key}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
      _ -> {:reply, {:error, :not_media}, state}
    end
  end

  def request(_message_id, _opts, _from, state) do
    {:reply, {:error, {:not_connected, state.status}}, state}
  end

  def timeout(message_id, state) do
    case Map.pop(state.pending.pending_media_retries, message_id) do
      {nil, _pending} ->
        {:noreply, state}

      {%{from: from}, remaining} ->
        GenServer.reply(from, {:error, :media_retry_timeout})
        {:noreply, Pending.put(state, :pending_media_retries, remaining)}
    end
  end

  defp message_media_ref(%{media: %Media.Ref{} = ref}), do: ref

  defp message_media_ref(%{content: %ExWapp.Message.Content{media: %Media.Ref{} = ref}}),
    do: ref

  defp message_media_ref(_message), do: nil

  defp validate_retry_media_key(key) when is_binary(key) and byte_size(key) == 32, do: :ok
  defp validate_retry_media_key(_key), do: {:error, :invalid_media_key}

  defp retry_media_timeout(opts) do
    case Keyword.get(opts, :timeout, 30_000) do
      value when is_integer(value) and value > 0 -> value
      _ -> 30_000
    end
  end
end
